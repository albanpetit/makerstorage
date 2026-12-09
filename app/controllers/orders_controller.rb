# frozen_string_literal: true

class OrdersController < ApplicationController
  include Auth

  before_action :verify_organization_access
  before_action :verify_organization_writer, only: %i[create update destroy advance import_project push_to_cart import_supplier_order import_lcsc_order assign_storage assign_bags assign_new_bags]
  before_action :set_order, only: %i[show update destroy advance import_project push_to_cart assign_storage assign_bags assign_new_bags]

  def index
    orders = current_organization.orders
      .includes(:supplier, :order_lines)
      .order(created_at: :desc)

    render inertia: "orders/index", props: {
      orders: orders.map { |order| serialize_order_summary(order) },
      suppliers: supplier_options,
      mouser_order_enabled: current_organization.mouser_order_configured?,
      digikey_order_enabled: current_organization.digikey_account_connected?
    }
  end

  def show
    render inertia: "orders/show", props: {
      order: serialize_order(@order),
      suppliers: supplier_options,
      # Lightweight pick-list for the "add from inventory" combobox: one row
      # per part of the organization, so sent after the order has rendered.
      parts: InertiaRails.defer do
        current_organization.parts.alphabetical.map do |part|
          { id: part.id, reference: part.reference, name: part.name, mpn: part.mpn, sku: part.sku }
        end
      end,
      # Catalog search tab: category pick-list + whether any provider is configured.
      categories: current_organization.categories.order(:name).map { |c| { id: c.id, name: c.name } },
      catalog_enabled: current_organization.supplier_lookup_configured?,
      # Project BOM import: pick-list of projects with a line count.
      projects: current_organization.projects.recent.includes(:project_lines).map do |project|
        { id: project.id, name: project.name, reference: project.reference, line_count: project.project_lines.size }
      end,
      # Mouser cart push is only meaningful when the key is set and this order is
      # for the Mouser supplier (its lines carry Mouser part numbers).
      mouser_cart_enabled: current_organization.mouser_order_configured? && @order.supplier.catalog_provider == "mouser",
      # Storage zones (flat, with parent_id) for the tree picker used to target
      # where received components land. In box & bag mode, coded boxes carry
      # the code of their next bag so the picker can offer a new one.
      storage_locations: serialize_storage_locations_with_next_bags,
      # Box & bag numbering: how "New bags" would treat the lines.
      bag_plan: (@order.bag_plan if current_organization.ipn_generation_mode == "box_bag" && @order.editable?)
    }
  end

  def create
    supplier = current_organization.suppliers.find_by(id: order_params[:supplier_id])
    unless supplier
      redirect_to orders_path, alert: t("flash.orders.choose_a_supplier_to_create_an")
      return
    end

    order = current_organization.orders.new(order_params)
    # A new order always starts the lifecycle: creating one as received would
    # skip the stock receipt, and cancelled makes no sense for a fresh order.
    order.status = "pending"
    order.ordered_at ||= Date.current

    saved =
      if order.reference.blank?
        order.save_with_generated_reference! { Order.next_reference(current_organization, supplier) }
      else
        order.save
      end

    if saved
      redirect_to order_path(order), notice: t("flash.orders.order_created", reference: order.reference)
    else
      redirect_to orders_path, alert: order.errors.full_messages.to_sentence.presence || t("flash.orders.could_not_create_order"),
        inertia: { errors: inertia_errors(order, as: :order) }
    end
  rescue ActiveRecord::RecordInvalid
    redirect_to orders_path, alert: order.errors.full_messages.to_sentence.presence || t("flash.orders.could_not_create_order"),
      inertia: { errors: inertia_errors(order, as: :order) }
  end

  def update
    # A received or cancelled order is a closed record (its stock receipt names
    # it): the page hides Edit, and a crafted request mustn't rewrite its
    # supplier, reference, or dates either.
    unless @order.editable?
      redirect_to order_path(@order), alert: t("flash.orders.this_order_is_and_can_no", status: t("order_statuses.#{@order.status}"))
      return
    end

    # Receiving credits stock, so it must go through #advance — never a plain
    # attribute write that would skip the ledger update.
    if order_params[:status] == "received"
      redirect_to order_path(@order), alert: t("flash.orders.use_mark_received_to_receive_an")
      return
    end

    if @order.update(order_params)
      redirect_to order_path(@order), notice: t("flash.orders.order_updated")
    else
      redirect_to order_path(@order), alert: @order.errors.full_messages.to_sentence.presence || t("flash.orders.could_not_update_order"),
        inertia: { errors: inertia_errors(@order, as: :order) }
    end
  end

  def destroy
    @order.destroy!
    redirect_to orders_path, notice: t("flash.orders.order_deleted")
  end

  def advance
    result = @order.advance!(user: current_user)

    unless result.advanced
      redirect_to order_path(@order), alert: t("flash.orders.this_order_is_already_received_or")
      return
    end

    if result.skipped.any?
      redirect_to order_path(@order),
        notice: t("flash.orders.order_marked_as_received", reference: @order.reference),
        alert: t("flash.orders.no_stock_recorded", count: result.skipped.size, parts: result.skipped.to_sentence)
      return
    end

    redirect_to order_path(@order), notice: t("flash.orders.order_marked_as", reference: @order.reference, status: t("order_statuses.#{result.status}"))
  end

  # Pulls a project's BOM into this order. Each matched line becomes (or tops up)
  # an order line; "shortfall" mode orders only what stock can't cover, "full"
  # orders the whole required quantity. Unmatched BOM lines can't be ordered, so
  # they're surfaced as a warning rather than silently dropped.
  def import_project
    unless @order.editable?
      redirect_to order_path(@order), alert: t("flash.orders.this_order_is_and_can_no", status: t("order_statuses.#{@order.status}"))
      return
    end

    project = current_organization.projects
      .includes(project_lines: { part: [ :part_storages, { part_suppliers: :supplier } ] })
      .find(params[:project_id])

    # Per part, summed across BOM lines (a part can appear on several).
    quantities = params[:mode].to_s == "shortfall" ? project.shortfall_by_part : project.required_by_part
    added = 0

    # All or nothing, so a line that fails doesn't leave the order half-imported.
    ActiveRecord::Base.transaction do
      quantities.each do |part, quantity|
        next unless quantity.positive?

        line = @order.order_lines.find_or_initialize_by(part_id: part.id)
        previous_quantity = line.quantity
        line.quantity = Quantity.sum(line.quantity, quantity)
        line.follow_price_breaks(previous_quantity)
        line.save!
        added += 1
      end

      @order.recalculate_total!
    end

    if added.zero?
      redirect_to order_path(@order), alert: t("flash.orders.nothing_to_import_from_no_matched", project_name: project.name)
      return
    end

    skipped = project.unmatched_lines.size
    notice = t("flash.orders.imported_from_project", count: added, project: project.name)
    if skipped.positive?
      redirect_to order_path(@order), notice: notice,
        alert: t("flash.orders.unmatched_bom_lines_skipped", count: skipped)
    else
      redirect_to order_path(@order), notice: notice
    end
  rescue ActiveRecord::RecordInvalid => e
    redirect_to order_path(@order), alert: t("flash.orders.nothing_was_imported", errors: e.record.errors.full_messages.to_sentence)
  end

  # Bulk-presets a single target storage zone for every line: each line gets one
  # full-quantity allocation at +storage_location_id+, replacing any existing
  # split. Operators then override special cases per line.
  def assign_storage
    unless @order.editable?
      redirect_to order_path(@order), alert: t("flash.orders.this_order_is_and_can_no", status: t("order_statuses.#{@order.status}"))
      return
    end

    location = current_organization.storage_locations.find_by(id: params[:storage_location_id])
    unless location
      redirect_to order_path(@order), alert: t("flash.orders.choose_a_storage_zone_to_assign")
      return
    end

    ActiveRecord::Base.transaction do
      @order.order_lines.each do |line|
        line.allocations.destroy_all
        line.allocations.create!(storage_location: location, quantity: line.quantity)
        line.follow_allocated_bag!
      end
    end

    count = @order.order_lines.size
    redirect_to order_path(@order), notice: t("flash.orders.storage_zone_set", count: count)
  end

  # "Fill from bags": lines not split yet go to the bag their part is already
  # stocked in (Order#allocate_lines_to_bags!); hand-made splits are kept.
  def assign_bags
    unless @order.editable?
      redirect_to order_path(@order), alert: t("flash.orders.this_order_is_and_can_no", status: t("order_statuses.#{@order.status}"))
      return
    end

    counts = @order.allocate_lines_to_bags!
    notice = [ t("flash.orders.bags_assigned", count: counts[:assigned]) ]
    notice << t("flash.orders.bags_kept", count: counts[:kept]) if counts[:kept].positive?
    notice << t("flash.orders.bags_missing", count: counts[:without_bag]) if counts[:without_bag].positive?
    redirect_to order_path(@order), notice: notice.join(" ")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to order_path(@order), alert: e.record.errors.full_messages.to_sentence
  end

  # "New bags" (box & bag numbering): like #assign_bags, and every line whose
  # part has no bag yet gets a new bag in the chosen box, which the part takes.
  def assign_new_bags
    unless @order.editable?
      redirect_to order_path(@order), alert: t("flash.orders.this_order_is_and_can_no", status: t("order_statuses.#{@order.status}"))
      return
    end
    unless current_organization.ipn_generation_mode == "box_bag"
      redirect_to order_path(@order), alert: t("flash.orders.new_bags_need_box_bag_mode")
      return
    end

    box = current_organization.storage_locations.of_type("box").where.not(code: [ nil, "" ]).find_by(id: params[:box_id])
    unless box
      redirect_to order_path(@order), alert: t("flash.orders.choose_a_box_for_new_bags")
      return
    end

    counts = ActivityEvent.without_recording { @order.allocate_lines_to_bags!(new_bags_in: box) }
    if counts[:created].positive?
      ActivityEvent.record!(current_organization, "update", @order, details: { "new_bags" => counts[:created], "box" => box.name })
    end

    notice = [ t("flash.orders.new_bags_created", count: counts[:created], box: box.name) ]
    notice << t("flash.orders.bags_assigned", count: counts[:assigned]) if counts[:assigned].positive?
    notice << t("flash.orders.bags_kept", count: counts[:kept]) if counts[:kept].positive?
    redirect_to order_path(@order), notice: notice.join(" ")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to order_path(@order), alert: e.record.errors.full_messages.to_sentence
  end

  # Pushes this order's lines to a Mouser cart via the Order/Cart API, returning
  # live pricing and (when Mouser provides one) a checkout URL. Only lines with a
  # known Mouser part number can be added, so the rest are reported as skipped.
  def push_to_cart
    client = SupplierCatalog.mouser_order_client(current_organization)
    unless client
      redirect_to order_path(@order), alert: t("flash.orders.add_a_mouser_order_api_key")
      return
    end

    # The Mouser part number each line carries via its part's link to this
    # order's supplier, fetched in one query rather than one per line.
    mouser_skus = PartSupplier.where(part_id: @order.order_lines.map(&:part_id), supplier_id: @order.supplier_id)
      .pluck(:part_id, :supplier_sku).to_h
    skus = @order.order_lines.map { |line| [ line, mouser_skus[line.part_id] ] }
    items = skus.filter_map { |line, sku| { supplier_sku: sku, quantity: line.quantity } if sku.present? }

    if items.empty?
      redirect_to order_path(@order), alert: t("flash.orders.no_line_has_a_mouser_part")
      return
    end

    cart = client.create_cart(items, currency: current_organization.currency)

    notice = if cart.merchandise_total.present?
      t("flash.orders.mouser_cart_built_with_total", count: items.size, total: "#{cart.merchandise_total} #{cart.currency}")
    else
      t("flash.orders.mouser_cart_built", count: items.size)
    end
    notice += t("flash.orders.checkout", checkout_url: cart.checkout_url) if cart.checkout_url.present?
    skipped = skus.count { |_line, sku| sku.blank? }
    notice += t("flash.orders.lines_without_mouser_number_skipped", count: skipped) if skipped.positive?

    redirect_to order_path(@order), notice: notice
  rescue SupplierCatalog::LookupError => e
    redirect_to order_path(@order), alert: e.message
  end

  # Imports a placed supplier order (Mouser web order number, or DigiKey sales
  # order number) into a new local order, reconciling each line to an existing
  # part or creating one.
  def import_supplier_order
    provider = params[:provider].presence || "mouser"
    client = order_client_for(provider)
    unless client
      redirect_to orders_path, alert: order_client_missing_message(provider)
      return
    end

    number = params[:order_number].to_s.strip
    if number.blank?
      redirect_to orders_path, alert: t("flash.orders.enter_an_order_number_to_import")
      return
    end

    label = provider_label(provider)
    supplier, = Supplier.ensure_catalog_provider(current_organization, provider)
    result = client.import_order(number)

    if result.lines.empty?
      redirect_to orders_path, alert: t("flash.orders.import_has_no_lines", provider: label, number: number)
      return
    end

    reference = result.order_number.presence || number
    if current_organization.orders.exists?(reference: reference)
      redirect_to orders_path, alert: t("flash.orders.import_already_imported", provider: label, reference: reference)
      return
    end

    order = build_imported_order(supplier, result, reference, label)
    # The parts the import had to create only carry a name and an MPN: fill
    # them from the catalogs (value, package, image, datasheet…) meanwhile.
    if created_part_ids.any? && current_organization.supplier_lookup_configured?
      PartCatalogRefreshJob.perform_later(current_organization, created_part_ids, current_user)
    end
    redirect_to order_path(order), notice: t("flash.orders.supplier_order_imported", count: result.lines.size, supplier: label, reference: reference)
  rescue SupplierCatalog::LookupError => e
    redirect_to orders_path, alert: e.message
  rescue ActiveRecord::RecordInvalid => e
    redirect_to orders_path, alert: t("flash.orders.could_not_import_that_order", errors: e.record.errors.full_messages.to_sentence)
  end

  # LCSC has no order API for us: its order CSV (downloaded from lcsc.com) is
  # read instead (SupplierCatalog::LcscOrderCsv), into a new order like an
  # API import. The reference is typed, else the file's name.
  def import_lcsc_order
    file = params[:file]
    return redirect_to(orders_path, alert: t("flash.orders.choose_an_lcsc_order_file")) unless file.respond_to?(:path)
    return redirect_to(orders_path, alert: BomParser.too_large_message) if BomParser.too_large?(file)

    lines = SupplierCatalog::LcscOrderCsv.parse(file.path, currency: current_organization.currency)
    reference = params[:reference].to_s.strip.presence || File.basename(file.original_filename.to_s, ".*").first(60).presence || "LCSC #{Date.current.iso8601}"
    if current_organization.orders.exists?(reference: reference)
      return redirect_to(orders_path, alert: t("flash.orders.import_already_imported", provider: "LCSC", reference: reference))
    end

    supplier, = Supplier.ensure_catalog_provider(current_organization, "lcsc")
    result = SupplierCatalog::OrderResult.new(order_number: reference, status: nil, placed_at: nil, lines: lines)
    order = build_imported_order(supplier, result, reference, "LCSC")
    if created_part_ids.any? && current_organization.supplier_lookup_configured?
      PartCatalogRefreshJob.perform_later(current_organization, created_part_ids, current_user)
    end
    redirect_to order_path(order), notice: t("flash.orders.supplier_order_imported", count: lines.size, supplier: "LCSC", reference: reference)
  rescue SupplierCatalog::LcscOrderCsv::FormatError => e
    redirect_to orders_path, alert: e.message
  rescue ActiveRecord::RecordInvalid => e
    redirect_to orders_path, alert: t("flash.orders.could_not_import_that_order", errors: e.record.errors.full_messages.to_sentence)
  end

  private

  def order_client_for(provider)
    case provider
    when "mouser" then SupplierCatalog.mouser_order_client(current_organization)
    when "digikey" then SupplierCatalog.digikey_order_client(current_organization)
    end
  end

  def order_client_missing_message(provider)
    if provider == "digikey"
      t("flash.orders.connect_your_digikey_account_in_settings")
    else
      t("flash.orders.add_a_mouser_order_api_key_2")
    end
  end

  def provider_label(provider)
    provider == "digikey" ? "DigiKey" : "Mouser"
  end

  # Persists an imported supplier order and its reconciled lines in one transaction.
  def build_imported_order(supplier, result, reference, label)
    ActiveRecord::Base.transaction do
      order = current_organization.orders.create!(
        supplier: supplier,
        status: "pending",
        ordered_at: (Date.parse(result.placed_at.to_s) rescue nil) || Date.current,
        reference: reference,
        notes: [ "Imported from #{label} order #{reference}", result.status ].compact.join(" — ")
      )

      result.lines.each do |line|
        part = reconcile_imported_part(supplier, line)
        order.order_lines.create!(part: part, quantity: line.quantity.positive? ? line.quantity : 1, unit_price: line.unit_price)
      end

      order.recalculate_total!
      order
    end
  end

  # Matches an imported line to an existing part by MPN or Mouser SKU, creating a
  # minimal part (under an "Uncategorized" category) when none exists, and keeps
  # the Mouser supplier link's SKU/price in sync.
  def reconcile_imported_part(supplier, line)
    part = existing_part_for(supplier, line)
    unless part
      part = current_organization.parts.create!(
        category: import_category,
        name: (line.description.presence || line.mpn.presence || line.supplier_sku).to_s.slice(0, 255),
        mpn: line.mpn.presence,
        manufacturer: line.manufacturer.presence
      )
      created_part_ids << part.id
    end

    link = part.part_suppliers.find_or_initialize_by(supplier_id: supplier.id)
    link.supplier_sku = line.supplier_sku.presence if link.supplier_sku.blank?
    link.unit_price ||= line.unit_price.presence
    link.save
    part
  end

  # Parts this import created (filled from the catalogs once it's saved).
  def created_part_ids
    @created_part_ids ||= []
  end

  # A supplier SKU only identifies a part at that supplier: another
  # distributor's catalog can reuse the same string for something else.
  def existing_part_for(supplier, line)
    if line.mpn.present?
      by_mpn = current_organization.parts.where("LOWER(mpn) = ?", line.mpn.downcase).first
      return by_mpn if by_mpn
    end
    return nil if line.supplier_sku.blank?

    current_organization.parts.joins(:part_suppliers)
      .find_by(part_suppliers: { supplier_id: supplier.id, supplier_sku: line.supplier_sku })
  end

  # Matched regardless of case, like category names are unique. A concurrent
  # import creating it first trips the unique index: use theirs.
  def import_category
    # Named in the user's language, like template categories; an existing
    # English "Uncategorized" (older imports) is reused.
    name = I18n.t("order_import.category")
    names = [ name, "Uncategorized" ].map(&:downcase).uniq
    find = -> { current_organization.categories.where("LOWER(name) IN (?)", names).order(:id).first }
    @import_category ||= begin
      find.call || current_organization.categories.create!(name: name)
    rescue ActiveRecord::RecordNotUnique
      find.call || raise
    end
  end

  def set_order
    @order = current_organization.orders
      .includes(:supplier, order_lines: [ :part, { allocations: :storage_location } ])
      .find(params[:id])
  end

  # id => zone map so each allocation's full path ("Room > Cabinet > Drawer")
  # resolves in memory instead of an N+1 while serializing lines.
  def location_path_cache
    @location_path_cache ||= StorageLocation.full_path_cache(current_organization.storage_locations)
  end

  def order_params
    params.require(:order).permit(:supplier_id, :reference, :status, :ordered_at, :expected_delivery, :notes)
  end

  def supplier_options
    current_organization.suppliers.alphabetical.map { |s| { id: s.id, name: s.name } }
  end

  def serialize_order_summary(order)
    {
      id: order.id,
      reference: order.reference,
      supplier_name: order.supplier.name,
      status: order.status,
      ordered_at: order.ordered_at&.iso8601,
      expected_delivery: order.expected_delivery&.iso8601,
      total_amount: (order.total_amount || order.computed_total).to_f,
      line_count: order.order_lines.size,
      created_at: order.created_at.iso8601
    }
  end

  def serialize_order(order)
    {
      id: order.id,
      reference: order.reference,
      status: order.status,
      editable: order.editable?,
      supplier: { id: order.supplier_id, name: order.supplier.name },
      ordered_at: order.ordered_at&.iso8601,
      expected_delivery: order.expected_delivery&.iso8601,
      notes: order.notes,
      total_amount: (order.total_amount || order.computed_total).to_f,
      lines: order.order_lines.map { |line| serialize_line(line) }
    }
  end

  def serialize_line(line)
    {
      id: line.id,
      quantity: line.quantity,
      received_quantity: line.received_quantity,
      remaining_quantity: Quantity.normalize(line.remaining_quantity),
      unit_price: line.unit_price&.to_f,
      subtotal: line.subtotal&.to_f,
      allocated_quantity: line.allocated_quantity,
      allocations: line.allocations.map { |a| serialize_allocation(a) },
      part: {
        id: line.part.id,
        reference: line.part.reference,
        name: line.part.name,
        unit: line.part.unit
      }
    }
  end

  def serialize_allocation(allocation)
    {
      id: allocation.id,
      storage_location_id: allocation.storage_location_id,
      storage_location_path: allocation.storage_location.full_path(cache: location_path_cache),
      quantity: allocation.quantity
    }
  end

  def serialize_storage_location(location, next_bag_code: nil)
    row = {
      id: location.id,
      name: location.name,
      location_type: location.location_type,
      code: location.code,
      parent_id: location.parent_id
    }
    next_bag_code ? row.merge(next_bag_code: next_bag_code) : row
  end

  def serialize_storage_locations_with_next_bags
    next_bag_codes = current_organization.ipn_generation_mode == "box_bag" ? StorageLocation.next_bag_codes(current_organization).transform_keys(&:id) : {}
    current_organization.storage_locations.alphabetical.map do |location|
      serialize_storage_location(location, next_bag_code: next_bag_codes[location.id])
    end
  end
end
