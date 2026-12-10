class Part < ApplicationRecord
  # Activity log (Auditable).
  audited ignore: %i[bag_assigned_at]

  # Associations
  belongs_to :organization
  belongs_to :category
  belongs_to :footprint, optional: true
  # Numbered bags (`Organization#bags_enabled`): the bag (a "bag" storage zone)
  # this part is kept in, or set aside for it until its stock arrives. Has
  # nothing to do with the IPN. See #claim_bag.
  belongs_to :bag, class_name: "StorageLocation", optional: true, inverse_of: :bag_occupant

  has_many :part_storages, dependent: :destroy
  has_many :storage_locations, through: :part_storages

  has_many :stock_movements, dependent: :restrict_with_error
  has_many :stocktake_lines, dependent: :destroy

  has_many :part_tags, dependent: :destroy
  has_many :tags, through: :part_tags

  has_many :part_suppliers, dependent: :destroy
  has_many :suppliers, through: :part_suppliers
  accepts_nested_attributes_for :part_suppliers, allow_destroy: true, reject_if: :all_blank

  has_many :order_lines, dependent: :restrict_with_error
  # Loan history: a part that was ever lent keeps its loans, like its movements.
  has_many :loan_lines, dependent: :restrict_with_error
  has_many :orders, through: :order_lines

  # Technical parameters ("Resistance: 4k7"). Saved with the part; their
  # errors are reported on :parameters (see #parameters_must_be_valid).
  has_many :part_parameters, dependent: :destroy, autosave: true, validate: false, inverse_of: :part
  has_many :parameter_definitions, through: :part_parameters

  # BOM lines matched to this part. Deleting the part un-matches them (back to
  # "none", like an unresolved import line) rather than blocking the delete or
  # leaving a dangling foreign key.
  has_many :project_lines, dependent: nil
  # Projects whose built kits become this part: deleting it leaves them with no built item.
  has_many :built_by_projects, class_name: "Project", foreign_key: :output_part_id, inverse_of: :output_part, dependent: :nullify

  # Pairs marked "not duplicates" (PartDuplicateDismissal), from either side.
  has_many :duplicate_dismissals, class_name: "PartDuplicateDismissal", dependent: :delete_all
  has_many :inverse_duplicate_dismissals, class_name: "PartDuplicateDismissal", foreign_key: :other_part_id,
           inverse_of: :other_part, dependent: :delete_all

  # Parts that can stand in for this one (PartAlternative, one row per pair):
  # use #alternative_links / #alternative_parts to read both sides.
  has_many :part_alternatives, dependent: :delete_all
  has_many :inverse_part_alternatives, class_name: "PartAlternative", foreign_key: :alternative_part_id,
           inverse_of: :alternative_part, dependent: :delete_all

  # Active Storage for images and datasheets
  has_many_attached :images
  has_one_attached :datasheet
  # Any other files kept with the part (application notes, 3D models, KiCad
  # symbols, firmware…), added and removed from the part sheet.
  has_many_attached :attachments
  include AttachmentValidation
  validates_attachment :images, content_types: AttachmentValidation::IMAGE_TYPES, max_size: 10.megabytes
  # Matches SupplierCatalog::RemoteFile's download cap.
  validates_attachment :datasheet, content_types: AttachmentValidation::PDF_TYPES, max_size: 25.megabytes
  validates_attachment :attachments, content_types: AttachmentValidation::ANY_TYPE, max_size: 50.megabytes
  MAX_ATTACHMENTS = 20
  validate :attachments_within_limit

  # Constants
  STATUSES = %w[active discontinued obsolete].freeze
  # The unit a part is counted in. Count units take whole quantities; measure
  # units (DECIMAL_UNITS) take up to three decimals: 2.5 m of wire, 0.5 L of
  # alcohol. Every quantity of the part (stock, movements, thresholds, BOM,
  # order and loan lines) is in this unit; changing it converts nothing.
  UNITS = %w[piece meter gram kilogram milliliter liter roll lot].freeze
  DECIMAL_UNITS = %w[meter gram kilogram milliliter liter].freeze
  # Shown after a measure quantity ("2.5 m"); count units show the bare number.
  UNIT_SYMBOLS = { "meter" => "m", "gram" => "g", "kilogram" => "kg", "milliliter" => "mL", "liter" => "L" }.freeze

  attribute :min_stock_threshold, Quantity::Type.new
  attribute :target_stock, Quantity::Type.new
  attribute :pack_size, Quantity::Type.new

  # Numbered bags: set when a new part's stock goes somewhere other than a bag
  # (an import row, an opening stock on a shelf), so it doesn't take a free bag
  # it would never fill. See #claim_bag.
  attr_accessor :skip_bag_claim

  # Callbacks - convert empty strings to nil for unique indexed fields
  before_validation :normalize_blank_values
  # Assign the internal part number from the org's IPN config once the part is
  # actually being persisted (see #assign_ipn).
  before_create :assign_ipn
  # Numbered bags: take the requested bag, or the first free one for a new
  # part. Before save so it also covers edits.
  before_save :claim_bag
  # Keeps the Tolerance / Voltage / Power fields and the Value in step with
  # the matching parameters.
  before_save :sync_parameter_fields
  # Declared after the restrict_with_error associations above, so it only runs
  # once the part is actually allowed to go.
  before_destroy :unmatch_project_lines

  # Validations
  validates :name, presence: true, length: { minimum: 2, maximum: 255 }
  validates :mpn, uniqueness: { scope: :organization_id, case_sensitive: false }, allow_blank: true
  validates :sku, uniqueness: { scope: :organization_id, case_sensitive: false }, allow_blank: true
  validates :barcode, uniqueness: { scope: :organization_id, case_sensitive: false }, allow_blank: true
  validates :ipn, uniqueness: { scope: :organization_id, case_sensitive: false }, allow_blank: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  # KiCad overrides of the category's symbol and the footprint's KiCad
  # footprint (see KicadLibrary).
  normalizes :kicad_symbol, :kicad_footprint, with: ->(value) { value.strip.presence }
  validates :kicad_symbol, :kicad_footprint, format: { with: KicadLibrary::REFERENCE_FORMAT, message: KicadLibrary::REFERENCE_MESSAGE },
    length: { maximum: 255 }, allow_blank: true
  validates :unit, presence: true, inclusion: { in: UNITS }
  validates :unit_price, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :min_stock_threshold, quantity: { greater_than_or_equal_to: 0, unit_of: :itself }
  validates :target_stock, quantity: { greater_than: 0, allow_nil: true, unit_of: :itself }
  validates :pack_size, quantity: { greater_than: 0, allow_nil: true, unit_of: :itself }
  validate :stock_must_suit_unit, if: :will_save_change_to_unit?
  validates :lead_time_days, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: MAX_INTEGER }, allow_nil: true
  # Hotlinked supplier image (e.g. Mouser, whose CDN blocks server-side download),
  # rendered directly in every member's browser: only https URLs on a supplier
  # image host (Makerstorage::SUPPLIER_IMAGE_HOSTS). Checked on change only, so a
  # part saved before the restriction stays editable (its image is just no
  # longer shown, see #hotlinked_image_url).
  validate :image_source_url_must_be_supplier_image, if: :image_source_url_changed?
  validate :category_must_belong_to_same_organization
  validate :footprint_must_belong_to_same_organization
  validate :bag_must_be_free, if: -> { bag_id.present? && will_save_change_to_bag_id? }
  validate :parameters_must_be_valid

  # Scopes
  scope :active, -> { where(status: "active") }
  scope :discontinued, -> { where(status: "discontinued") }
  scope :obsolete, -> { where(status: "obsolete") }
  scope :rohs_compliant, -> { where(rohs_compliant: true) }

  # Low stock: total quantity < minimum threshold. Left join so a part that has
  # never been stocked (no part_storages row) counts as 0 — an inner join would
  # drop it, hiding it from alerts even though #low_stock? is true for it.
  scope :low_stock, -> {
    left_joins(:part_storages)
      .group("parts.id")
      .having("COALESCE(SUM(part_storages.quantity), 0) < parts.min_stock_threshold")
  }

  # Critical stock: total quantity = 0
  scope :out_of_stock, -> {
    left_joins(:part_storages)
      .group("parts.id")
      .having("COALESCE(SUM(part_storages.quantity), 0) = 0")
  }

  # Sufficient stock (left join, as above, so never-stocked parts are judged too)
  scope :sufficient_stock, -> {
    left_joins(:part_storages)
      .group("parts.id")
      .having("COALESCE(SUM(part_storages.quantity), 0) >= parts.min_stock_threshold")
  }

  # Extended search. Escape LIKE wildcards (%, _, \) in the user's query so they
  # match literally rather than acting as wildcards, and declare the escape char.
  scope :search, ->(query) {
    q = "%#{sanitize_sql_like(query)}%"
    where(
      "parts.name LIKE :q ESCAPE '\\' OR parts.mpn LIKE :q ESCAPE '\\' OR " \
      "parts.description LIKE :q ESCAPE '\\' OR parts.sku LIKE :q ESCAPE '\\' OR " \
      "parts.manufacturer LIKE :q ESCAPE '\\' OR parts.value LIKE :q ESCAPE '\\' OR " \
      "parts.barcode LIKE :q ESCAPE '\\'",
      q: q
    )
  }

  scope :alphabetical, -> { order(:name) }
  scope :recent, -> { order(created_at: :desc) }

  # Methods - Images
  # +url+ when it points at a supplier image host (http is upgraded to https),
  # else nil. Controllers pass catalog lookup results through this, so an
  # unexpected host drops the image rather than refusing the part.
  def self.supplier_image_url(url)
    uri = URI.parse(url.to_s.strip)
    return nil unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?

    host = uri.host.downcase
    return nil unless Makerstorage::SUPPLIER_IMAGE_HOSTS.any? { |allowed| host == allowed || host.end_with?(".#{allowed}") }

    URI::HTTPS.build(host: host, path: uri.path.presence || "/", query: uri.query).to_s
  rescue URI::InvalidURIError
    nil
  end

  # The hotlinked image to show, if it is (still) an allowed supplier image.
  def hotlinked_image_url
    self.class.supplier_image_url(image_source_url) if image_source_url.present?
  end

  # Methods - Stock
  # Total stock across every storage location. When part_storages has already
  # been preloaded (via `includes`), sum the in-memory collection so callers on
  # list pages don't fire a fresh SUM query per part — the N+1 that bit the
  # parts index, alerts, suppliers, and dashboard. Falls back to a single
  # aggregate query when the association isn't loaded.
  def total_quantity
    Quantity.normalize(part_storages.loaded? ? part_storages.to_a.sum(&:quantity) : part_storages.sum(:quantity))
  end

  # Whether this part's quantities may have decimals (a measure unit).
  def decimal_quantities?
    DECIMAL_UNITS.include?(unit)
  end

  # The unit's name for messages ("pieces", "meters").
  def unit_label
    I18n.t("units.#{unit}", default: unit.to_s)
  end

  # Where stock with no explicit target zone lands (e.g. an order line received
  # without a storage split): the part's bag, else the first zone the part was
  # ever stocked in, skipping bags it left empty (free for another part). Ordered
  # by id: an unordered `storage_locations.first` would let the database pick a
  # different zone from one receipt to the next. Uses preloaded part_storages
  # when present.
  def fallback_storage_location
    return current_bag if current_bag

    storages = stock_rows.sort_by(&:id)
    (storages.find { |storage| !(storage.quantity.zero? && storage.storage_location.bag?) } ||
      storages.first)&.storage_location
  end

  # The stock rows worth showing as the part's locations: those holding stock,
  # or, when it's out of stock everywhere, the zones it was kept in that aren't
  # bags. A stock row stays behind at 0 when a part leaves a zone; an emptied
  # bag is free for another part, so it isn't listed as this one's.
  def listed_part_storages
    storages = stock_rows
    stocked = storages.reject { |storage| storage.quantity.zero? }
    stocked.any? ? stocked : storages.reject { |storage| storage.storage_location.bag? }
  end

  def low_stock?
    total_quantity < min_stock_threshold
  end

  def out_of_stock?
    total_quantity.zero?
  end

  def stock_status
    return :out_of_stock if out_of_stock?
    return :low_stock if low_stock?
    :sufficient
  end

  # Methods - Status
  def active?
    status == "active"
  end

  def discontinued?
    status == "discontinued"
  end

  def obsolete?
    status == "obsolete"
  end

  # Methods - References
  # Human-facing short reference used across scans, movements, alerts, etc.:
  # prefer the manufacturer part number, then the internal SKU, falling back to
  # the name so there is always something to display.
  def reference
    mpn.presence || sku.presence || name
  end

  # Methods - Suppliers
  def preferred_supplier
    part_suppliers.find_by(is_preferred: true)&.supplier
  end

  def preferred_part_supplier
    part_suppliers.find_by(is_preferred: true)
  end

  # Best price to put on an order line for +supplier_id+: the link to that
  # supplier, then the preferred supplier link, then the part's own cost basis.
  # With a +quantity+, the link's price break for that quantity applies.
  def order_unit_price(supplier_id, quantity = nil)
    link = part_suppliers.find_by(supplier_id: supplier_id) || preferred_part_supplier
    link&.unit_price_for(quantity) || unit_price
  end

  # Price history: this part's priced lines on orders that weren't cancelled,
  # oldest first (by order date, else the day the order was created), or
  # newest first with +direction+ :desc.
  def purchase_price_lines(direction = :asc)
    sql = direction == :desc ? "DESC" : "ASC"
    order_lines.joins(:order).where.not(orders: { status: "cancelled" }).where.not(unit_price: nil)
      .includes(order: :supplier)
      .order(Arel.sql("COALESCE(orders.ordered_at, DATE(orders.created_at)) #{sql}, order_lines.id #{sql}"))
  end

  # Mirrors unit_price (the part's cost basis for stock valuation) onto the
  # preferred supplier's price. Called from PartSupplier when links change so
  # the two never drift. Leaves a manually-entered price untouched when there is
  # no preferred supplier price to sync from.
  def sync_unit_price_from_preferred!
    price = preferred_part_supplier&.unit_price
    return if price.nil? || unit_price == price

    update_column(:unit_price, price)
  end

  # Numbered bags: whether the part took its bag but none of its units
  # ever went in (no stock there, no movement there since it took it) — a bag
  # set aside, e.g. by "New bags" on an order, waiting for the delivery.
  def bag_unstocked?
    return false if bag_id.nil?

    !part_storages.where(storage_location_id: bag_id).where("quantity > 0").exists? &&
      !stock_movements.where(storage_location_id: bag_id).where("created_at >= ?", bag_assigned_at || Time.at(0)).exists?
  end

  # The bag the part is in right now: its bag while its stock is there, or
  # while the bag waits for its first units, or while units lent from it are
  # still out. nil once it was emptied out of it (the bag is free again, see
  # Organization#free_bags).
  def stock_rows
    part_storages.loaded? ? part_storages.to_a : part_storages.includes(:storage_location).to_a
  end
  private :stock_rows

  def current_bag
    return if bag.nil?
    return bag if bag_unstocked?

    bag if part_storages.where(storage_location_id: bag_id).where("quantity > 0").exists? ||
      loan_lines.outstanding.where(storage_location_id: bag_id).exists?
  end

  # Gives the part's bag back (numbered bags): the part keeps its stock
  # records and its IPN, and no longer points at the bag.
  def release_bag!
    return if bag_id.nil?

    update_columns(bag_id: nil, bag_assigned_at: nil)
  end

  # Methods - Alternatives

  # This part's PartAlternative rows, from either side.
  def alternative_links
    PartAlternative.involving(id)
  end

  # The parts linked to this one as alternatives.
  def alternative_parts
    organization.parts.where(id: alternative_links.select(:part_id))
      .or(organization.parts.where(id: alternative_links.select(:alternative_part_id)))
      .where.not(id: id)
  end

  # Methods - Parameters
  #
  # Sets parameter values from a { parameter definition id => text } hash
  # (the part form's). Only the listed parameters change; a blank text removes
  # one. Saved with the part; another organization's parameter fails its
  # validation (callers keep to the organization's ids, see PartsController).
  def parameter_values=(values)
    values = values.to_h.transform_keys(&:to_i)
    definitions = ParameterDefinition.where(id: values.keys).index_by(&:id)

    values.each do |definition_id, text|
      definition = definitions[definition_id] or next
      existing = part_parameters.find { |parameter| parameter.parameter_definition_id == definition_id }
      text = text.to_s.strip

      if text.empty?
        existing&.mark_for_destruction
      elsif existing
        existing.value = text
      else
        part_parameters.build(parameter_definition: definition, value: text)
      end
    end
  end

  # Creates the parameters this part's Value, Tolerance, Voltage and Power
  # fields provide and that it doesn't have yet (installing the standard
  # parameters on existing parts). Returns how many it created.
  def fill_parameters_from_fields!
    parameter_sources.count do |definition, text|
      next false if part_parameters.any? { |parameter| parameter.parameter_definition_id == definition.id }

      part_parameters.create(parameter_definition: definition, value: text).persisted?
    end
  end

  def activity_label
    [ ipn, name ].compact_blank.join(" · ")
  end

  # Raised by #destroy_with_history! when the part can't go even with its history.
  class HistoryDeletionError < StandardError; end

  # What a plain #destroy refuses to delete (ledger and order history), counted
  # for the delete dialog.
  def history_counts
    {
      movements: stock_movements.count,
      orders: order_lines.distinct.count(:order_id),
      loans: loan_lines.distinct.count(:loan_id),
      open_loans: loan_lines.outstanding.distinct.count(:loan_id)
    }
  end

  def history?
    stock_movements.exists? || order_lines.exists? || loan_lines.exists?
  end

  # Deletes the part along with the history a plain #destroy keeps: its stock
  # movements (and so its stock rows), its lines on purchase orders (order
  # totals recomputed) and on settled loans. For a part entered by mistake,
  # e.g. supplies received with an order. Its bag is free once it's gone.
  # Refused while a loan still has some of it out. One transaction.
  def destroy_with_history!
    transaction do
      lock!
      raise HistoryDeletionError, I18n.t("errors.parts.on_open_loan") if loan_lines.outstanding.exists?

      order_ids = order_lines.distinct.pluck(:order_id)
      loan_ids = loan_lines.distinct.pluck(:loan_id)

      ActivityEvent.without_recording do
        movements = StockMovement.where(part_id: id)
        lines = OrderLine.where(part_id: id)
        StocktakeLine.where(part_id: id).delete_all
        StocktakeLine.where(stock_movement_id: movements.select(:id)).update_all(stock_movement_id: nil)
        movements.delete_all
        OrderLineAllocation.where(order_line_id: lines.select(:id)).delete_all
        lines.delete_all
        LoanLine.where(part_id: id).delete_all
        Loan.where(id: loan_ids).where.missing(:loan_lines).destroy_all
        part_storages.reload
        destroy!
      end
      organization.orders.where(id: order_ids).find_each(&:recalculate_total!)
      ActivityEvent.record!(organization, "destroy", self, details: { "history" => true })
    end
    self
  rescue ActiveRecord::RecordNotDestroyed => e
    raise HistoryDeletionError, e.record.errors.full_messages.to_sentence.presence || e.message
  end

  private

  # Checked only when files are being attached, so other saves don't load them.
  def attachments_within_limit
    return unless attachment_changes.key?("attachments") && attachments.size > MAX_ATTACHMENTS

    errors.add(:attachments, :too_many_files, count: MAX_ATTACHMENTS)
  end

  # [definition, text] for each parameter a field of this part provides: the
  # Tolerance / Voltage / Power fields for the parameters of those names, and
  # the Value for the first Ω, F or H parameter of the category's template it
  # reads as (a resistor's "4k7"). Only values the parameter accepts.
  def parameter_sources(fields: ParameterDefinition::FIELD_PARAMETERS.keys, value: true)
    return [] if organization.nil?

    names = ParameterDefinition::FIELD_PARAMETERS.slice(*fields)
    by_name = names.any? ? organization.parameter_definitions.where("LOWER(name) IN (?)", names.values.map(&:downcase)).index_by { |d| d.name.downcase } : {}
    sources = names.filter_map do |field, name|
      definition = by_name[name.downcase]
      text = self[field].to_s.strip
      [ definition, text ] if definition && text.present? && (!definition.number? || definition.parse(text))
    end

    if value && self.value.present? && category
      definitions = organization.parameter_definitions.where(id: category.parameter_template_ids, value_type: "number", unit: ParameterDefinition::VALUE_UNITS).index_by(&:id)
      match = category.parameter_template_ids.filter_map { |id| definitions[id] }.find { |definition| definition.parse(self.value) }
      sources << [ match, self.value.strip ] if match
    end
    sources
  end

  # Before save, both ways: a parameter changed in this save (the form) wins
  # and is copied to its field; otherwise a changed field (catalog lookup, CSV
  # import, older forms) updates its parameter. A changed Value updates its
  # template parameter but nothing writes the Value back.
  def sync_parameter_fields
    return if organization.nil?

    touched = part_parameters.loaded? ? part_parameters.select { |p| p.new_record? || p.changed? || p.marked_for_destruction? } : []
    touched_ids = touched.map(&:parameter_definition_id)

    ParameterDefinition::FIELD_PARAMETERS.each do |field, name|
      parameter = touched.find { |p| p.parameter_definition.name.casecmp?(name) } or next
      self[field] = parameter.marked_for_destruction? ? nil : field_text(parameter)
    end

    changed_fields = ParameterDefinition::FIELD_PARAMETERS.keys.select { |field| will_save_change_to_attribute?(field) }
    value_changed = will_save_change_to_value? || will_save_change_to_category_id?
    return if changed_fields.empty? && !value_changed

    sources = parameter_sources(fields: changed_fields, value: value_changed)
    sources.each do |definition, text|
      next if touched_ids.include?(definition.id)

      existing = part_parameters.find { |p| p.parameter_definition_id == definition.id }
      existing ? existing.value = text : part_parameters.build(parameter_definition: definition, value: text)
    end

    # A field emptied removes its parameter (the Value never does).
    changed_fields.each do |field|
      next if self[field].present?

      name = ParameterDefinition::FIELD_PARAMETERS[field]
      part_parameters.each do |p|
        p.mark_for_destruction if p.persisted? && touched_ids.exclude?(p.parameter_definition_id) && p.parameter_definition.name.casecmp?(name)
      end
    end
  end

  # A parameter's value as its field shows it: a bare number gets its unit
  # ("5" → "5%"), anything else stays as typed ("1/4W").
  def field_text(parameter)
    text = parameter.value.to_s.strip
    definition = parameter.parameter_definition
    text.match?(/\d\z/) ? definition.display(text, definition.parse(text)) : text
  end

  def parameters_must_be_valid
    part_parameters.each do |parameter|
      next if parameter.marked_for_destruction? || parameter.valid?

      label = parameter.parameter_definition&.name || "Parameter"
      parameter.errors.each { |error| errors.add(:parameters, "#{label}: #{error.message}") }
    end
  end

  def unmatch_project_lines
    project_lines.update_all(part_id: nil, match_type: "none", updated_at: Time.current)
  end

  # Convert blank strings to nil for unique indexed fields
  def normalize_blank_values
    self.sku = nil if sku.blank?
    self.mpn = nil if mpn.blank?
    self.barcode = nil if barcode.blank?
    self.ipn = nil if ipn.blank?
  end

  # Stamp the internal part number from the organization's IPN engine. In
  # `manual` mode the operator types the reference (or leaves it blank), so we
  # never auto-generate; an explicitly supplied `ipn` in any mode is also left
  # as-is. Otherwise we draw the next reference from the org config and advance
  # its shared counter.
  #
  # A drawn reference can already be taken — a random-mode collision, or a
  # counter the operator manually rewound over existing numbers — so we redraw
  # from the next seed until we find a free one (bounded, so a misconfiguration
  # can't spin forever). This is the "collision triggers a fresh draw" behavior
  # the settings UI promises.
  #
  # The whole thing runs under a row lock so concurrent part creations in the
  # same org can't consume the same sequence number, and it sits in the create
  # transaction so a failed insert rolls the counter advance back too.
  def assign_ipn
    return if ipn.present? || organization.nil?
    return if organization.ipn_generation_mode == "manual"

    organization.with_lock do
      sequence = organization.ipn_next_sequence
      candidate = organization.next_ipn(category_code: category&.code, sequence: sequence)

      attempts = 0
      while organization.parts.exists?(ipn: candidate) && attempts < 100
        sequence += 1
        candidate = organization.next_ipn(category_code: category&.code, sequence: sequence)
        attempts += 1
      end

      self.ipn = candidate
      organization.update_column(:ipn_next_sequence, sequence + 1)
    end
  end

  # With numbered bags on, a new part takes the first free bag (none free: the
  # part is created without one). A previous occupant that emptied the bag
  # gives it up (its leftover empty stock row in the bag is dropped). The IPN
  # is left alone.
  #
  # Runs under the organization's row lock so two parts created at once can't
  # draw the same free bag.
  def claim_bag
    return if organization.nil?

    auto = new_record? && !skip_bag_claim && bag_id.nil? && organization.bags_enabled?
    return unless auto || will_save_change_to_bag_id?

    organization.with_lock do
      self.bag = organization.free_bags.first if auto
      next unless will_save_change_to_bag_id?

      if bag
        previous = organization.parts.where(bag_id: bag_id).where.not(id: id).first
        if previous
          PartStorage.where(part: previous, storage_location: bag, quantity: 0).delete_all
          previous.release_bag!
        end
        self.bag_assigned_at = Time.current
      else
        self.bag_assigned_at = nil
      end
    end
  end

  def bag_must_be_free
    if bag.nil? || bag.organization_id != organization_id || !bag.bag?
      errors.add(:bag, :bag_other_organization)
    elsif organization && !organization.free_bags(for_part: self).exists?(id: bag.id)
      errors.add(:bag, :bag_taken, code: bag.code)
    end
  end

  def image_source_url_must_be_supplier_image
    return if image_source_url.blank? || image_source_url == self.class.supplier_image_url(image_source_url)

    errors.add(:image_source_url, :image_host, hosts: Makerstorage::SUPPLIER_IMAGE_HOSTS.to_sentence)
  end

  # A count unit only holds whole stock: switching a part with 2.5 m in stock
  # back to pieces would leave fractions the unit can't show.
  def stock_must_suit_unit
    return if decimal_quantities? || new_record?

    if part_storages.where("quantity <> ROUND(quantity)").exists? ||
       [ min_stock_threshold, target_stock, pack_size ].any? { |value| !Quantity.whole?(value) }
      errors.add(:unit, :fractional_stock, unit: unit_label)
    end
  end

  def category_must_belong_to_same_organization
    if category.present? && category.organization_id != organization_id
      errors.add(:category, :same_organization)
    end
  end

  def footprint_must_belong_to_same_organization
    if footprint.present? && footprint.organization_id != organization_id
      errors.add(:footprint, :same_organization)
    end
  end
end
