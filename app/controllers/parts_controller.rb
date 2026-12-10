# frozen_string_literal: true

class PartsController < ApplicationController
  include Auth
  include OptionListSerializers

  before_action :verify_organization_access
  before_action :verify_organization_writer, only: %i[
    create update destroy import lookup extract refresh_from_catalog
    bulk_move bulk_update_category bulk_update_status bulk_update_tags bulk_assign_supplier bulk_refresh_from_catalog
  ]
  # Bulk delete is scoped to admins/owners, not the general writer role: unlike
  # every other bulk action it's irreversible and can wipe parts org-wide, so it
  # gets the stricter gate that single-part destroy doesn't need.
  before_action :verify_organization_admin, only: %i[bulk_destroy]
  before_action :set_part, only: %i[show edit update destroy refresh_from_catalog]

  # Each AI read is billed to the organization's own Anthropic key.
  rate_limit to: 20, within: 10.minutes, only: :extract, by: -> { current_user.id }, store: AUTH_RATE_LIMIT_STORE,
             with: -> { render json: { error: t("flash.parts.too_many_ai_reads") }, status: :too_many_requests }

  # Raised when the add-part form's opening stock can't be recorded.
  class InitialStockError < StandardError; end

  # Purchase prices shown in the part detail's price history.
  PRICE_HISTORY_LIMIT = 50

  def index
    query = PartsIndexQuery.new(current_organization, params)

    render inertia: "parts/index", props: {
      parts: serialize_parts_in_order(query.page_ids),
      filters: query.filters,
      pagination: query.pagination,
      facets: query.facets,
      # Parameters shown as columns: the selected category's template.
      parameter_columns: query.parameter_columns,
      total_count: query.total_count,
      total_units: query.total_units,
      # Every matching id, so "select all matching" and the "hidden by filters"
      # count work across pages without loading the parts themselves.
      matching_ids: query.matching_ids,
      # Only loaded when the CSV import dialog asks for it (to preview which
      # rows are new and which update an existing part).
      part_identifiers: InertiaRails.optional { part_identifiers },
      categories: serialize_categories,
      footprints: serialize_footprints,
      suppliers: serialize_suppliers,
      tags: serialize_tags,
      storage_locations: serialize_storage_locations,
      supplier_lookup_enabled: current_organization.supplier_lookup_configured?,
      ai_entry_enabled: current_organization.ai_entry_configured?,
      ipn_manual_entry: current_organization.ipn_generation_mode == "manual",
      bag_options: bag_options,
      bag_boxes: bag_boxes,
      open_add: params[:new].present?,
      add_prefill: add_prefill,
      # The user's import still running here, or finished but not yet reported.
      part_import: current_organization.part_imports.where(user: current_user).unseen.order(:id).last&.as_status_json,
      # Compares every part of the organization: sent after the page has
      # rendered, so a big inventory doesn't wait on it.
      duplicate_groups_count: InertiaRails.defer { PartDuplicates.new(current_organization).count }
    }
  end

  # Full list rows for the parts a CSV export or label print needs, which may
  # sit on other pages than the one displayed: either explicit +part_ids+
  # (the selection) or every part matching the list's +filters+.
  def rows
    ids = if params.key?(:part_ids)
      current_organization.parts.where(id: Array(params[:part_ids])).alphabetical.pluck(:id)
    else
      PartsIndexQuery.new(current_organization, params.fetch(:filters, {})).matching_ids
    end

    render json: { parts: serialize_parts_in_order(ids) }
  end

  def show
    # The part detail lives in the sidebar (opened from the inventory list and
    # other pages), which fetches this action as JSON. The payload carries both
    # the part detail and the option lists its embedded edit modal needs.
    respond_to do |format|
      format.json do
        movements = @part.stock_movements
          .includes(:storage_location, :user)
          .order(created_at: :desc)
          .limit(10)

        current_bag_id = @part.current_bag&.id
        render json: {
          part: serialize_part_full(@part),
          # The bag the part is in, then the fullest zone, first: the stock form
          # preselects the first one, never a bag another part holds.
          storages: @part.listed_part_storages
            .sort_by { |ps| [ ps.storage_location_id == current_bag_id ? 0 : 1, -ps.quantity, ps.id ] }
            .map { |ps| serialize_part_storage(ps, location_paths) },
          movements: movements.map { |movement| serialize_part_movement(movement) },
          reservations: serialize_part_reservations(@part),
          loans: serialize_part_loans(@part),
          price_history: serialize_price_history(@part),
          consumption: serialize_part_consumption(@part),
          alternatives: serialize_part_alternatives(@part),
          equivalents: PartEquivalents.new(@part).suggestions.map { |suggestion| serialize_equivalent(suggestion) },
          storage_locations: serialize_storage_locations,
          categories: serialize_categories,
          footprints: serialize_footprints,
          suppliers: serialize_suppliers,
          tags: serialize_tags,
          supplier_lookup_enabled: current_organization.supplier_lookup_configured?,
          ipn_manual_entry: current_organization.ipn_generation_mode == "manual",
          history: @part.history_counts
        }
      end
      # There's no standalone detail page anymore; send a direct visit or stale
      # bookmark to the inventory list, where the sidebar opens instead.
      format.html { redirect_to parts_path }
    end
  end

  def edit
    # JSON: the edit-part modal (opened from the list/detail pages) fetches the
    # full part on demand. HTML: the standalone edit page, kept as a fallback.
    respond_to do |format|
      format.json { render json: { part: serialize_part_full(@part), bag_options: bag_options(@part), bag_boxes: bag_boxes } }
      format.html do
        render inertia: "parts/edit", props: {
          part: serialize_part_full(@part),
          categories: serialize_categories,
          footprints: serialize_footprints,
          suppliers: serialize_suppliers,
          tags: serialize_tags,
          supplier_lookup_enabled: current_organization.supplier_lookup_configured?,
          ipn_manual_entry: current_organization.ipn_generation_mode == "manual"
        }
      end
    end
  end

  def create
    part = current_organization.parts.build(part_params)
    part.image_source_url = Part.supplier_image_url(params[:image_url])
    # The datasheet read by AI-assisted entry, kept with the new part.
    part.datasheet.attach(params[:datasheet_file]) if params[:datasheet_file].is_a?(ActionDispatch::Http::UploadedFile)

    # The part, its new bag and its opening stock land together: a refused
    # stock movement must not leave the part created behind an error.
    stock_errors = []
    saved = ActiveRecord::Base.transaction do
      raise ActiveRecord::Rollback unless take_new_bag(part)

      place_in_initial_bag(part)
      raise ActiveRecord::Rollback unless part.save

      assign_initial_stock(part)
      true
    rescue InitialStockError, ActiveRecord::RecordInvalid => e
      stock_errors = e.respond_to?(:record) ? e.record.errors.full_messages : [ e.message ]
      raise ActiveRecord::Rollback
    end

    if saved
      attach_remote_datasheet(part)
      # What the add-part dialog needs to print the new part's label.
      part.part_storages.reset
      flash[:created_part] = {
        id: part.id, name: part.name, ipn: part.ipn, mpn: part.mpn, sku: part.sku, barcode: part.barcode,
        location_names: part.listed_part_storages.map { |storage| storage.storage_location.name }
      }
      # Created from a scanned supplier label: back to the scanner, on the new
      # part, ready for the next bag.
      if params[:return_to] == "scan"
        redirect_to scan_path(code: "part:#{part.id}"), notice: t("flash.parts.part_created_successfully")
      else
        redirect_to parts_path, notice: t("flash.parts.part_created_successfully")
      end
    else
      # No flash alert here: the add-part modal renders these errors inline, and
      # a page-level alert would surface behind the still-open dialog instead.
      errors = inertia_errors(part, as: :part)
      errors["initial_quantity"] = stock_errors if stock_errors.any?
      redirect_back_or_to parts_path, inertia: { errors: errors }
    end
  end

  # Parts matching ?q= (IPN, name, MPN, SKU, value…), OPTIONS_LIMIT at a
  # time, for pickers that search on the server (PartPicker) instead of
  # receiving the whole inventory with the page.
  OPTIONS_LIMIT = 20

  def options
    query = params[:q].to_s.strip
    scope = current_organization.parts
    if query.present?
      like = "%#{Part.sanitize_sql_like(query)}%"
      scope = scope.search(query).or(scope.where("parts.ipn LIKE ? ESCAPE '\\'", like))
    end

    parts = scope.alphabetical.limit(OPTIONS_LIMIT).map do |part|
      { id: part.id, reference: part.reference, name: part.name, unit: part.unit, pack_size: part.pack_size }
    end
    render json: { parts: parts }
  end

  # Queries the organization's configured supplier catalogs (Mouser, DigiKey, LCSC) for a
  # manufacturer part number and returns normalized matches as JSON for the
  # add-part dialog to prefill from. Async fetch, not an Inertia visit.
  def lookup
    mpn = params[:mpn].to_s.strip
    return render(json: { error: t("flash.parts.enter_a_part_number_to_search") }, status: :unprocessable_entity) if mpn.blank?

    results = SupplierCatalog.lookup(current_organization, mpn: mpn)
    render json: { results: results.map { |result| result.as_json.merge(datasheet_token: datasheet_token_for(result.datasheet_url)) } }
  rescue SupplierCatalog::NotConfiguredError
    render json: { error: t("flash.parts.no_supplier_catalog_is_configured_add") }, status: :unprocessable_entity
  rescue SupplierCatalog::LookupError => e
    render json: { error: e.message }, status: :bad_gateway
  end

  # "Fetch from supplier" on the part sheet: fills the part from the org's
  # catalogs (PartCatalogRefresh) and answers JSON for the sheet to reload.
  def refresh_from_catalog
    result = PartCatalogRefresh.new(@part).call
    message = case result.status
    when :updated then t("flash.parts.catalog_refresh_updated", provider: provider_label(result.provider))
    when :unchanged then t("flash.parts.catalog_refresh_unchanged", provider: provider_label(result.provider))
    when :not_found then t("flash.parts.catalog_refresh_not_found")
    else t("flash.parts.catalog_refresh_no_reference")
    end
    render json: { status: result.status, message: message, fields: result.fields }
  rescue SupplierCatalog::NotConfiguredError
    render json: { error: t("flash.parts.no_supplier_catalog_is_configured_add") }, status: :unprocessable_entity
  rescue SupplierCatalog::LookupError => e
    render json: { error: e.message }, status: :bad_gateway
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
  end

  # AI-assisted entry: reads the photos / datasheet the add-part dialog sends
  # with the organization's Claude key (PartExtraction) and returns the fields
  # to prefill as JSON. Nothing is saved. Async fetch, not an Inertia visit.
  def extract
    result = PartExtraction.new(current_organization).extract(Array(params[:files]), hint: params[:hint])
    render json: { result: result }
  rescue PartExtraction::NotConfiguredError, PartExtraction::InvalidFileError => e
    render json: { error: e.message }, status: :unprocessable_entity
  rescue PartExtraction::BusyError => e
    render json: { error: e.message }, status: :service_unavailable
  rescue PartExtraction::Error => e
    render json: { error: e.message }, status: :bad_gateway
  end

  def update
    # On a saved part, assigning tag_ids writes the tag links immediately; run the
    # whole edit in one transaction so a rejected edit doesn't keep them.
    saved = ActiveRecord::Base.transaction do
      # The form shows the bag the part is in (Part#current_bag): sending it
      # back unchanged changes nothing; another bag moves the part there.
      previous_bag = @part.current_bag if bags_enabled?
      attributes = part_params
      attributes.delete(:bag_id) if attributes.key?(:bag_id) && attributes[:bag_id].to_s == previous_bag&.id.to_s
      @part.assign_attributes(attributes)
      raise ActiveRecord::Rollback unless take_new_bag(@part)

      target_bag = @part.bag if @part.bag_id_changed?
      stray_bags = target_bag ? stray_bags_of(@part) : []
      # "Store a part here" on a scanned bag it's already in: gather there.
      gather_bag = target_bag || (previous_bag if params[:gather_stock].present?)
      # Only from a fresh catalog lookup; a plain edit doesn't send it, so an
      # existing hotlinked image is preserved.
      @part.image_source_url = Part.supplier_image_url(params[:image_url]) if params[:image_url].present?
      @part.save || raise(ActiveRecord::Rollback)
      [ previous_bag, *stray_bags ].compact.uniq.each { |bag| move_stock_to_new_bag(@part, bag, target_bag) } if target_bag
      gather_stock_into_bag(@part, gather_bag) if gather_bag && params[:gather_stock].present?
      true
    rescue ActiveRecord::RecordInvalid => e
      @part.errors.add(:bag, e.record.errors.full_messages.to_sentence)
      raise ActiveRecord::Rollback
    end

    if saved && params[:return_to] == "scan"
      # "Store a part here" on a scanned bag: back to the scanner, on the bag.
      bag = @part.current_bag
      redirect_to scan_path(code: bag&.code.presence || "part:#{@part.id}"), notice: t("flash.parts.part_stored_in_bag", reference: @part.reference, bag: bag&.code.to_s)
    elsif !saved && params[:return_to] == "scan"
      redirect_back_or_to scan_path, alert: @part.errors.full_messages.to_sentence
    elsif saved
      attach_remote_datasheet(@part)
      # Return to wherever the edit was launched (list, detail, or the standalone
      # edit page) so the modal flow stays put instead of navigating away.
      redirect_back_or_to edit_part_path(@part), notice: t("flash.parts.part_updated_successfully")
    else
      # No page-level alert: the edit modal renders these errors inline, and one
      # would otherwise surface behind the still-open dialog.
      redirect_back_or_to edit_part_path(@part), inertia: { errors: inertia_errors(@part, as: :part) }
    end
  end

  # A part with history (movements, order or loan lines) is refused unless an
  # admin asks to delete that history too (+with_history+).
  def destroy
    return destroy_with_history if ActiveModel::Type::Boolean.new.cast(params[:with_history])

    if @part.destroy
      redirect_to parts_path, notice: t("flash.parts.part_deleted_successfully")
    else
      redirect_back_or_to parts_path, alert: @part.errors.full_messages.to_sentence
    end
  end

  # Bulk relocation: for each selected part, all of its stock (across every
  # location it currently sits in) is transferred into +storage_location_id+ via
  # matching out/in ledger movements. Parts with no positive stock are left as-is.
  def bulk_move
    parts = current_organization.parts.where(id: bulk_part_ids).includes(part_storages: :storage_location)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if parts.empty?

    destination = current_organization.storage_locations.find_by(id: params[:storage_location_id])
    return bulk_error(t("flash.parts.choose_a_destination_location")) unless destination

    moved = parts.count { |part| relocate_part_stock(part, destination) }

    redirect_back_or_to parts_path, notice: t("flash.parts.bulk_moved", count: moved, location: destination.name)
  end

  def bulk_destroy
    parts = current_organization.parts.where(id: bulk_part_ids)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if parts.empty?

    destroyed = parts.select { |part| part.destroy }
    skipped = parts.size - destroyed.size

    notice = t("flash.parts.bulk_deleted", count: destroyed.size)
    notice += " #{t('flash.parts.bulk_delete_skipped', count: skipped)}" if skipped.positive?

    redirect_back_or_to parts_path, notice: notice
  end

  def bulk_update_category
    parts = current_organization.parts.where(id: bulk_part_ids)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if parts.empty?

    category = current_organization.categories.find_by(id: params[:category_id])
    return bulk_error(t("flash.parts.choose_a_category")) unless category

    updated = parts.update_all(category_id: category.id, updated_at: Time.current)
    record_bulk_update(updated, "category" => category.name)
    redirect_back_or_to parts_path, notice: t("flash.parts.bulk_category", count: updated, category: category.name)
  end

  def bulk_update_status
    parts = current_organization.parts.where(id: bulk_part_ids)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if parts.empty?

    status = params[:status].to_s
    return bulk_error(t("flash.parts.choose_a_valid_status")) unless Part::STATUSES.include?(status)

    updated = parts.update_all(status: status, updated_at: Time.current)
    record_bulk_update(updated, "status" => status)
    redirect_back_or_to parts_path, notice: t("flash.parts.bulk_status", count: updated, status: t("part_statuses.#{status}"))
  end

  # Adds or removes the given tags on every selected part. Tags already present
  # (add) or already absent (remove) on a given part are simply left alone.
  def bulk_update_tags
    parts = current_organization.parts.where(id: bulk_part_ids)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if parts.empty?

    tag_ids = current_organization.tags.where(id: Array(params[:tag_ids])).pluck(:id)
    return bulk_error(t("flash.parts.choose_at_least_one_tag")) if tag_ids.empty?

    part_ids = parts.pluck(:id)
    tag_names = current_organization.tags.where(id: tag_ids).order(:name).pluck(:name)

    if params[:mode] == "remove"
      PartTag.where(part_id: part_ids, tag_id: tag_ids).delete_all
      record_bulk_update(part_ids.size, "tags_removed" => tag_names)
      redirect_back_or_to parts_path, notice: t("flash.parts.bulk_tags_removed", count: part_ids.size, tags: t("flash.parts.tags", count: tag_ids.size))
    else
      # Single query for existing links instead of a per-part tag_ids lookup,
      # then a single bulk insert for whatever's missing.
      existing = PartTag.where(part_id: part_ids, tag_id: tag_ids).pluck(:part_id, :tag_id).to_set
      rows = part_ids.flat_map do |part_id|
        tag_ids.reject { |tag_id| existing.include?([ part_id, tag_id ]) }
          .map { |tag_id| { part_id: part_id, tag_id: tag_id } }
      end
      PartTag.insert_all(rows) if rows.any?
      record_bulk_update(part_ids.size, "tags_added" => tag_names)
      redirect_back_or_to parts_path, notice: t("flash.parts.bulk_tags_added", count: part_ids.size, tags: t("flash.parts.tags", count: tag_ids.size))
    end
  end

  # Links the given supplier to every selected part, marking it preferred
  # (PartSupplier#ensure_single_preferred demotes any prior preferred link and
  # Part#sync_unit_price_from_preferred! keeps unit_price in step).
  def bulk_assign_supplier
    parts = current_organization.parts.where(id: bulk_part_ids).includes(:part_suppliers)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if parts.empty?

    supplier = current_organization.suppliers.find_by(id: params[:supplier_id])
    return bulk_error(t("flash.parts.choose_a_supplier")) unless supplier

    ActiveRecord::Base.transaction do
      parts.each do |part|
        link = part.part_suppliers.to_a.find { |ps| ps.supplier_id == supplier.id } || part.part_suppliers.build(supplier: supplier)
        link.is_preferred = true
        link.save!
      end
      record_bulk_update(parts.size, "supplier" => supplier.name)
    end

    redirect_back_or_to parts_path, notice: t("flash.parts.bulk_supplier", count: parts.size, supplier: supplier.name)
  rescue ActiveRecord::RecordInvalid => e
    bulk_error(t("flash.parts.no_supplier_was_assigned", errors: e.record.errors.full_messages.to_sentence))
  end

  # Fills the selected parts from the supplier catalogs in the background
  # (PartCatalogRefreshJob): one lookup per part takes a few seconds.
  def bulk_refresh_from_catalog
    return bulk_error(t("flash.parts.no_supplier_catalog_is_configured_add")) unless current_organization.supplier_lookup_configured?

    ids = current_organization.parts.where(id: bulk_part_ids).pluck(:id)
    return bulk_error(t("flash.parts.select_at_least_one_part")) if ids.empty?

    PartCatalogRefreshJob.perform_later(current_organization, ids, current_user)
    redirect_back_or_to parts_path, notice: t("flash.parts.bulk_catalog_refresh", count: ids.size)
  end

  # Starts a CSV import (PartCsvImport) in the background: the file is kept
  # in tmp/imports/ for PartCsvImportJob, and the inventory page follows the
  # import through #import_status.
  def import
    file = params[:file]
    return redirect_to(parts_path, alert: t("flash.parts.please_choose_a_csv_file_to")) unless file.respond_to?(:path)
    return redirect_to(parts_path, alert: BomParser.too_large_message) if BomParser.too_large?(file)
    # One import at a time per user: the next one waits until this one is over.
    running = current_organization.part_imports.where(user: current_user).unfinished.order(:id).last
    running&.give_up_if_stalled!
    return redirect_to(parts_path, alert: t("flash.parts.import_already_running")) if running && !running.finished?

    rows = begin
      PartCsvImport.count_rows(file.path)
    rescue CSV::MalformedCSVError
      return redirect_to(parts_path, alert: t("flash.parts.could_not_parse_that_file_as"))
    end
    return redirect_to(parts_path, alert: t("flash.parts.nothing_to_import")) if rows.zero?
    if rows > PartImport::MAX_ROWS
      return redirect_to(parts_path, alert: t("flash.parts.too_many_import_rows", count: rows, max: PartImport::MAX_ROWS))
    end

    PartImport.sweep(current_organization)
    part_import = current_organization.part_imports.create!(
      user: current_user, filename: File.basename(file.original_filename.to_s).presence || "import.csv", total_rows: rows
    )
    FileUtils.mkdir_p(PartImport::DIRECTORY)
    FileUtils.cp(file.path, part_import.file_path)
    PartCsvImportJob.perform_later(part_import)

    redirect_to parts_path, notice: t("flash.parts.import_started", count: rows)
  end

  # Progress of one of the user's imports, polled by the inventory page. A
  # finished import is reported once: it's then marked seen.
  def import_status
    part_import = current_organization.part_imports.where(user: current_user).find(params[:id])
    part_import.give_up_if_stalled!
    part_import.update_column(:seen_at, Time.current) if part_import.finished? && part_import.seen_at.nil?
    render json: part_import.as_status_json
  end

  private

  def destroy_with_history
    return verify_organization_admin unless current_user.admin_of?(current_organization)

    @part.destroy_with_history!
    redirect_to parts_path, notice: t("flash.parts.part_deleted_with_history")
  rescue Part::HistoryDeletionError => e
    redirect_back_or_to parts_path, alert: e.message
  end

  def bulk_part_ids
    Array(params[:part_ids]).map(&:to_i).reject(&:zero?).uniq
  end

  # Bulk edits write their rows directly (update_all, insert_all) or touch
  # child rows only, so the activity log gets one summary event instead.
  def record_bulk_update(count, details)
    ActivityEvent.record!(current_organization, "update", details: { "updated" => count, **details }) if count.positive?
  end

  # Redirects with a flash alert AND an Inertia `errors` prop, so the client's
  # `onError` callback fires instead of `onSuccess` — without this, a rejected
  # bulk action still looks like a success to the visit that triggered it (the
  # response is a redirect either way), closing the dialog and clearing the
  # selection before the user can read why it failed.
  def bulk_error(message)
    redirect_back_or_to parts_path, alert: message, inertia: { errors: { base: message } }
  end

  # Moves every positive-stock location of +part+ into +destination+, recording
  # an out at the source and an in at the destination for each. Wrapped in a
  # transaction so a source is never emptied without its matching deposit. The
  # destination's own bucket is skipped (nothing to move). Returns whether any
  # stock was actually relocated.
  #
  # Stock that changed since the page loaded makes a movement fail validation;
  # that part's transfer is rolled back and reported as not moved rather than
  # raising.
  def relocate_part_stock(part, destination)
    moved = false

    ActiveRecord::Base.transaction do
      part.part_storages.each do |storage|
        next if storage.storage_location_id == destination.id || storage.quantity <= 0

        quantity = storage.quantity
        source = storage.storage_location

        current_organization.stock_movements.create!(
          part: part, storage_location: source, user: current_user,
          movement_type: "out", quantity_delta: -quantity, reason: "Bulk move to #{destination.name}", transfer: true
        )
        current_organization.stock_movements.create!(
          part: part, storage_location: destination, user: current_user,
          movement_type: "in", quantity_delta: quantity, reason: "Bulk move from #{source.name}", transfer: true
        )
        moved = true
      end
    end

    moved
  rescue ActiveRecord::RecordInvalid
    false
  end

  # The opening stock goes to the chosen zone, else (numbered bags) into the
  # bag the part just took.
  # Numbered bags: a new part whose opening stock goes into a chosen zone takes
  # that zone's bag when it is one, and no bag at all when the stock goes
  # elsewhere, instead of claiming a free bag it would leave empty.
  def place_in_initial_bag(part)
    return if params[:initial_location_id].blank? || (Quantity.parse(params[:initial_quantity]) || 0) <= 0 || part.bag_id.present?

    location = current_organization.storage_locations.find_by(id: params[:initial_location_id])
    if location&.bag? && bags_enabled?
      part.bag = location
    else
      part.skip_bag_claim = true
    end
  end

  def assign_initial_stock(part)
    quantity = Quantity.parse(params[:initial_quantity]) || 0
    return if quantity <= 0
    raise InitialStockError, t("flash.parts.quantity_is_too_large") if quantity > ApplicationRecord::MAX_INTEGER

    location = if params[:initial_location_id].present?
      current_organization.storage_locations.find_by(id: params[:initial_location_id])
    else
      part.bag
    end
    return unless location

    StockMovement.create!(
      organization: current_organization,
      part: part,
      storage_location: location,
      user: current_user,
      movement_type: "in",
      quantity_delta: quantity,
      reason: "Initial stock"
    )
  end

  # Downloads+attaches the supplier datasheet when the add-part form was
  # prefilled from a catalog lookup. Runs in a background job so a slow or
  # unreachable host never stalls the request; RemoteFile guards against SSRF
  # and treats any failure as a no-op.
  #
  # The catalog image is NOT downloaded here: Mouser's image CDN sits behind
  # Akamai bot protection that serves an "Access Denied" page to any server-side
  # client. Instead we persist the source URL (see create/update) and hotlink it
  # from the browser, which is far more likely to be allowed. A manually uploaded
  # image takes precedence over the hotlink (see #part_thumbnail_url).
  #
  # Only a URL a catalog lookup returned is fetched: the lookup hands it out
  # signed (#datasheet_token_for), so a form can't make the server download
  # any address it likes.
  def attach_remote_datasheet(part)
    datasheet_url = verified_datasheet_url(params[:datasheet_token])
    AttachRemotePartAssetsJob.perform_later(part, datasheet_url: datasheet_url) if datasheet_url
  end

  # How long the add-part form may take to send a looked-up datasheet back.
  DATASHEET_TOKEN_TTL = 1.day

  def datasheet_token_for(url)
    return nil if url.blank?

    datasheet_verifier.generate(url, purpose: datasheet_token_purpose, expires_in: DATASHEET_TOKEN_TTL)
  end

  def verified_datasheet_url(token)
    datasheet_verifier.verified(token, purpose: datasheet_token_purpose) if token.is_a?(String) && token.present?
  end

  def datasheet_verifier
    Rails.application.message_verifier("supplier_datasheet")
  end

  # Tied to the organization: a token from one lookup can't be replayed in another.
  def datasheet_token_purpose
    "datasheet-#{current_organization.id}"
  end

  # What a scanned supplier label knows about a part that isn't in the
  # inventory yet (see ScansController#label_lookup), to prefill the add dialog.
  def add_prefill
    return unless params[:new].present? && params[:prefill].is_a?(ActionController::Parameters)

    prefill = params[:prefill].permit(:mpn, :manufacturer, :provider, :supplier_sku, :quantity, :bag_id).to_h
    prefill.transform_values { |value| value.to_s.strip.first(255) }.compact_blank.presence
  end

  def provider_label(provider)
    Supplier::CATALOG_PROVIDER_DEFAULTS.dig(provider.to_s, :name) || provider.to_s
  end

  def set_part
    @part = current_organization.parts.find(params[:id])
  end

  # Numbered bags: a part moved to another bag takes the stock it held in
  # its old one along, through the ledger.
  def move_stock_to_new_bag(part, previous_bag, bag)
    return if previous_bag == bag

    quantity = PartStorage.find_by(part: part, storage_location: previous_bag)&.quantity || 0
    return unless quantity.positive?

    current_organization.stock_movements.create!(
      part: part, storage_location: previous_bag, user: current_user,
      movement_type: "out", quantity_delta: -quantity, reason: "Moved to bag #{bag.code}", transfer: true
    )
    current_organization.stock_movements.create!(
      part: part, storage_location: bag, user: current_user,
      movement_type: "in", quantity_delta: quantity, reason: "Moved from #{"bag " if previous_bag.bag?}#{previous_bag.code.presence || previous_bag.name}", transfer: true
    )
  end

  # "Store a part here" on a scanned bag: the part physically goes into its
  # bag, so the stock it has anywhere else follows it there.
  def gather_stock_into_bag(part, bag)
    part.part_storages.where("quantity > 0").where.not(storage_location_id: bag.id).includes(:storage_location).each do |storage|
      move_stock_to_new_bag(part, storage.storage_location, bag)
    end
  end

  # Numbered bags: the bags another part takes where this part still has
  # stock (put there by mistake). Picking a bag for the part takes that stock
  # along, so a shared bag goes back to holding one component.
  def stray_bags_of(part)
    current_organization.storage_locations.bags
      .where(id: part.part_storages.where("quantity > 0").select(:storage_location_id)).to_a
      .select { |bag| current_organization.bag_taker(bag, except: part) }
  end

  def bags_enabled?
    current_organization.bags_enabled?
  end

  # Numbered bags: the bags the part form offers (the free ones, counting a bag
  # only this part's stock sits in, plus the part's own), or nil when the
  # organization doesn't use numbered bags.
  def bag_options(part = nil)
    return unless bags_enabled?

    bags = current_organization.free_bags(for_part: part).select(:id, :code).to_a
    current = part&.current_bag
    if current && bags.none? { |bag| bag.id == current.id } && current_organization.bag_available_for?(current, part)
      bags.unshift(current)
    end
    bags.map { |bag| { id: bag.id, code: bag.code } }
  end

  # Numbered bags: the boxes the part form can open a new bag in (those
  # with a code, which bags are numbered from), with the code that bag gets.
  def bag_boxes
    return unless bags_enabled?

    StorageLocation.next_bag_codes(current_organization).map do |box, next_code|
      { id: box.id, name: box.name, next_code: next_code }
    end
  end

  # Numbered bags: `part[new_bag_box_id]` asks for a fresh bag at the end
  # of that box (instead of an existing one), which the part then takes. Runs
  # inside the save's transaction so a refused part leaves no empty bag behind.
  # Returns false, with the reason on the part's errors, when the bag can't be
  # made.
  def take_new_bag(part)
    box_id = params.dig(:part, :new_bag_box_id).presence
    return true unless box_id && bags_enabled?

    box = current_organization.storage_locations.of_type("box").find_by(id: box_id)
    if box.nil?
      part.errors.add(:bag, :bag_other_organization)
      return false
    end

    part.bag = box.add_bags!(1).first
    true
  rescue ActiveRecord::RecordInvalid => e
    part.errors.add(:bag, e.record.errors.full_messages.to_sentence)
    false
  end

  def part_params
    permitted = params.require(:part).permit(
      :name, :mpn, :sku, :barcode, :ipn, :bag_id, :manufacturer, :description,
      :value, :tolerance, :voltage_rating, :power_rating, :package_type,
      :category_id, :footprint_id,
      :unit_price, :min_stock_threshold, :target_stock, :unit, :pack_size,
      :status, :rohs_compliant, :storage_notes,
      :kicad_symbol, :kicad_footprint,
      images: [],
      tag_ids: [],
      # Parameter definition id => value ("" removes it).
      parameter_values: {},
      part_suppliers_attributes: [
        :id, :supplier_id, :supplier_sku, :unit_price, :lead_time_days,
        :url, :is_preferred, :notes, :_destroy, { price_breaks: %i[quantity unit_price] }
      ]
    )
    # Through-association ids are looked up across every organization, and a
    # foreign tag then fails PartTag's validation as an exception (a 500). Keep
    # only this organization's tags.
    permitted[:tag_ids] = current_organization.tags.where(id: permitted[:tag_ids]).pluck(:id) if permitted.key?(:tag_ids)
    # Same for parameters: drop ids that aren't this organization's.
    if permitted.key?(:parameter_values)
      values = permitted[:parameter_values].to_h
      owned = current_organization.parameter_definitions.where(id: values.keys.map(&:to_i)).pluck(:id).to_set
      permitted[:parameter_values] = values.select { |id, _| owned.include?(id.to_i) }
    end
    # The bag is picked only when the organization uses numbered bags.
    if bags_enabled?
      permitted[:bag_id] = permitted[:bag_id].presence if permitted.key?(:bag_id)
    else
      permitted.delete(:bag_id)
    end
    permitted
  end

  # URL for the part's thumbnail in the list. A manually uploaded image wins
  # (local, reliable); otherwise fall back to the hotlinked supplier image URL,
  # which the browser loads directly. Returns nil when there's neither, so the
  # row shows the placeholder icon.
  #
  # For an uploaded image we serve the original blob (sized down by the browser)
  # rather than a resized variant: variants need an image processor
  # (libvips/ImageMagick) that isn't guaranteed to be installed, and a missing
  # processor turns every thumbnail into a broken image.
  def part_thumbnail_url(part)
    if part.images.attached? && part.images.first.content_type.to_s.start_with?("image/")
      stored_file_path_for(part.images.first)
    else
      part.hotlinked_image_url
    end
  end

  # Serializes the parts with +ids+ (already scoped to the organization) in
  # the order given, with the associations serialize_part reads preloaded.
  def serialize_parts_in_order(ids)
    parts = current_organization.parts.where(id: ids)
      .includes(:category, :footprint, :tags, part_storages: :storage_location, part_suppliers: :supplier,
                part_parameters: :parameter_definition)
      .with_attached_images
      .index_by(&:id)
    ids.filter_map { |id| parts[id] }.map { |part| serialize_part(part) }
  end

  def part_identifiers
    rows = current_organization.parts.pluck(:mpn, :sku)
    { mpns: rows.filter_map { |mpn, _| mpn.presence }.uniq, skus: rows.filter_map { |_, sku| sku.presence }.uniq }
  end

  def serialize_part(part)
    {
      id: part.id,
      name: part.name,
      mpn: part.mpn,
      sku: part.sku,
      ipn: part.ipn,
      barcode: part.barcode,
      manufacturer: part.manufacturer,
      description: part.description,
      value: part.value,
      package_type: part.package_type,
      status: part.status,
      tag_names: part.tags.map(&:name),
      thumbnail_url: part_thumbnail_url(part),
      # Compute from the preloaded associations (see index eager-loading) rather
      # than `part.total_quantity`/`part.preferred_supplier`, which each fire a
      # fresh query per part and turn the list into an N+1.
      total_quantity: Quantity.sum(part.part_storages.map(&:quantity)),
      min_stock_threshold: part.min_stock_threshold,
      unit: part.unit,
      unit_price: part.unit_price&.to_f,
      location_names: part.listed_part_storages.map { |storage| storage.storage_location.name },
      supplier_name: part.part_suppliers.find(&:is_preferred)&.supplier&.name,
      category: part.category ? { id: part.category.id, name: part.category.name, color: part.category.color } : nil,
      footprint: part.footprint ? { id: part.footprint.id, name: part.footprint.name } : nil,
      parameters: serialize_part_parameters(part)
    }
  end

  def serialize_part_parameters(part)
    part.part_parameters.sort_by { |parameter| parameter.name.downcase }.map do |parameter|
      { id: parameter.parameter_definition_id, name: parameter.name, value: parameter.value, display: parameter.display_value }
    end
  end

  # Confirmed projects holding this part, directly or through their
  # sub-assemblies (empty when reservations are off).
  def serialize_part_reservations(part)
    Project.reservations_of(current_organization, part).map do |project, quantity|
      { project_id: project.id, reference: project.reference, name: project.name, quantity: quantity }
    end
  end

  # Parts linked as alternatives (PartAlternative), the most in stock first.
  def serialize_part_alternatives(part)
    links = part.alternative_links.to_a
    others = current_organization.parts.where(id: links.map { |link| link.other_id(part.id) })
      .includes(:footprint, :part_storages).index_by(&:id)
    links.filter_map do |link|
      other = others[link.other_id(part.id)]
      other && { id: link.id, note: link.note, part: serialize_alternative_part(other) }
    end.sort_by { |entry| [ -entry[:part][:total_quantity], entry[:part][:name].downcase ] }
  end

  def serialize_equivalent(suggestion)
    {
      part: serialize_alternative_part(suggestion.part),
      matched: suggestion.matched,
      better: suggestion.better,
      missing: suggestion.missing
    }
  end

  def serialize_alternative_part(part)
    {
      id: part.id,
      reference: part.reference,
      name: part.name,
      mpn: part.mpn,
      manufacturer: part.manufacturer,
      value: part.value,
      footprint: part.footprint&.name,
      status: part.status,
      total_quantity: part.part_storages.sum(&:quantity)
    }
  end

  # Open loans holding some of this part, oldest first.
  def serialize_part_loans(part)
    today = current_organization.local_date
    part.loan_lines.outstanding.joins(:loan).merge(Loan.active).includes(:loan).order("loans.created_at", :id)
      .group_by(&:loan)
      .map do |loan, lines|
        { loan_id: loan.id, reference: loan.reference, borrower_name: loan.borrower_name,
          quantity: lines.sum(&:outstanding_quantity), due_on: loan.due_on&.iso8601, overdue: loan.overdue?(today) }
      end
  end

  # The part's purchase prices, oldest first (the last PRICE_HISTORY_LIMIT).
  def serialize_price_history(part)
    part.purchase_price_lines(:desc).limit(PRICE_HISTORY_LIMIT).reverse.map do |line|
      order = line.order
      {
        order_id: order.id,
        order_reference: order.reference,
        status: order.status,
        supplier_name: order.supplier.name,
        date: (order.ordered_at || order.created_at.to_date).iso8601,
        quantity: line.quantity,
        unit_price: line.unit_price.to_f
      }
    end
  end

  # Usage over the organization's window and the threshold it suggests
  # (PartConsumption), plus the last months for the sparkline.
  def serialize_part_consumption(part)
    consumption = PartConsumption.new(current_organization)
    entry = consumption.for_part(part)

    {
      window_days: consumption.window_days,
      consumed: entry&.consumed || 0,
      movements: entry&.movements || 0,
      monthly_rate: entry ? entry.monthly_rate.round(1) : 0,
      days_left: entry&.days_left(part.total_quantity),
      cover_days: entry&.cover_days,
      suggested_threshold: entry&.suggested_threshold,
      last_used_at: entry&.last_used_at&.iso8601,
      months: consumption.monthly(part)
    }
  end

  def serialize_part_full(part)
    serialize_part(part).merge(
      tolerance: part.tolerance,
      voltage_rating: part.voltage_rating,
      power_rating: part.power_rating,
      package_type: part.package_type,
      target_stock: part.target_stock,
      pack_size: part.pack_size,
      lead_time_days: part.lead_time_days,
      rohs_compliant: part.rohs_compliant,
      storage_notes: part.storage_notes,
      kicad_symbol: part.kicad_symbol,
      kicad_footprint: part.kicad_footprint,
      category_id: part.category_id,
      footprint_id: part.footprint_id,
      # Modular storage: the bag the part is in, read from its stock (else the
      # one reserved for it); nil once emptied.
      bag_id: (bag = part.current_bag)&.id,
      bag_code: bag&.code,
      tag_ids: part.tag_ids,
      tags: part.tags.map { |tag| { id: tag.id, name: tag.name, color: tag.color } },
      part_suppliers: part.part_suppliers.includes(:supplier).map { |ps| serialize_part_supplier(ps) },
      files: serialize_part_files(part)
    )
  end

  # The datasheet first, then the other files in the order they were added.
  def serialize_part_files(part)
    files = part.attachments_attachments.includes(:blob).order(:created_at, :id).to_a
    files.unshift(part.datasheet_attachment) if part.datasheet.attached?
    files.map do |file|
      {
        id: file.id,
        filename: file.filename.to_s,
        content_type: file.content_type,
        byte_size: file.byte_size,
        created_at: file.created_at.iso8601,
        url: stored_file_path_for(file),
        datasheet: file.name == "datasheet"
      }
    end
  end

  def serialize_part_storage(ps, paths)
    location = ps.storage_location
    {
      location_id: location.id,
      location_name: location.name,
      location_path: location.path_names(cache: paths),
      quantity: ps.quantity
    }
  end

  # id => zone map so each storage's path resolves in memory, not a query per level.
  def location_paths
    @location_paths ||= StorageLocation.full_path_cache(current_organization.storage_locations)
  end

  def serialize_part_movement(movement)
    {
      id: movement.id,
      created_at: movement.created_at.iso8601,
      movement_type: movement.movement_type,
      quantity_delta: movement.quantity_delta,
      reason: movement.reason,
      location_name: movement.storage_location.name,
      user_name: movement.user ? "#{movement.user.firstname} #{movement.user.lastname}".strip : nil
    }
  end

  def serialize_part_supplier(ps)
    {
      id: ps.id,
      supplier_id: ps.supplier_id,
      supplier_name: ps.supplier.name,
      supplier_sku: ps.supplier_sku,
      unit_price: ps.unit_price&.to_f,
      lead_time_days: ps.lead_time_days,
      url: ps.url,
      is_preferred: ps.is_preferred,
      notes: ps.notes,
      price_breaks: ps.price_breaks_for_json
    }
  end
end
