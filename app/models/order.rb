class Order < ApplicationRecord
  # Activity log (Auditable).
  audited

  include GeneratedReference

  # Associations
  belongs_to :organization
  belongs_to :supplier
  has_many :order_lines, dependent: :destroy
  has_many :parts, through: :order_lines

  # Constants
  STATUSES = %w[pending shipped received cancelled].freeze
  # Forward-only lifecycle an order steps through via #advance!. "cancelled" sits
  # outside this line — it's set directly, not stepped into.
  ADVANCE_SEQUENCE = %w[pending shipped received].freeze

  # Orders whose stock hasn't arrived yet.
  OPEN_STATUSES = %w[pending shipped].freeze

  # Outcome of #advance!: whether it moved, the status it landed on, and any line
  # references that couldn't be credited to stock on receipt.
  AdvanceResult = Struct.new(:advanced, :status, :skipped, keyword_init: true)

  # Validations
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :total_amount, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :reference, uniqueness: { scope: :organization_id }, allow_blank: true
  validate :supplier_must_belong_to_same_organization
  validate :status_transition_must_be_allowed, on: :update, if: :status_changed?

  # Scopes
  scope :recent, -> { order(ordered_at: :desc) }
  scope :of_status, ->(status) { where(status: status) }
  scope :pending, -> { where(status: "pending") }
  scope :received, -> { where(status: "received") }

  # Builds a human-readable, per-organization-unique reference of the form
  # "PO-YYYYMMDD-<supplier>" for a supplier's order on a given day. A second
  # order for the same supplier on the same day would otherwise reuse the exact
  # string, so we append "-2", "-3", ... until we find one that's free within
  # the organization.
  def self.next_reference(organization, supplier, date: Date.current)
    base = "PO-#{date.strftime('%Y%m%d')}-#{supplier.id}"
    reference = base
    suffix = 1
    while organization.orders.exists?(reference: reference)
      suffix += 1
      reference = "#{base}-#{suffix}"
    end
    reference
  end

  # How much of each part is already on its way (on a pending or shipped order),
  # as part_id => quantity. Reordering subtracts it so a repeated "order" click,
  # or a reorder the next day, doesn't order the same shortfall twice.
  def self.incoming_quantities(organization, part_ids)
    OrderLine.joins(:order)
      .where(orders: { organization_id: organization.id, status: OPEN_STATUSES }, part_id: part_ids)
      .group(:part_id)
      .sum(:quantity)
      .transform_values { |quantity| Quantity.normalize(quantity) }
  end

  # Methods
  def pending?
    status == "pending"
  end

  def shipped?
    status == "shipped"
  end

  def received?
    status == "received"
  end

  def cancelled?
    status == "cancelled"
  end

  # Lines and metadata may only be changed while the order is still open. Once
  # received (stock credited) or cancelled, it's frozen so edits can't desync the
  # ledger.
  def editable?
    !received? && !cancelled?
  end

  def computed_total
    order_lines.sum("quantity * unit_price")
  end

  # Recompute and persist total_amount from the current lines. Called after any
  # line is added, repriced, or removed so the stored total never drifts.
  def recalculate_total!
    update_column(:total_amount, computed_total)
  end

  # Steps the order one place along ADVANCE_SEQUENCE, crediting stock when it
  # reaches "received". Row-locks and re-reads status inside the transaction so
  # two concurrent advances can't both credit stock (the second blocks, then
  # re-evaluates the already-advanced status). Returns an AdvanceResult; when
  # already at the end, +advanced+ is false.
  def advance!(user:)
    advanced = false
    next_status = nil
    skipped = []

    with_lock do
      # A cancelled order sits outside the sequence (index nil) and must stay
      # put — falling back to the start would resurrect it and credit stock.
      current_index = ADVANCE_SEQUENCE.index(status)
      next_status = current_index && ADVANCE_SEQUENCE[current_index + 1]
      break unless next_status

      @advancing = true
      update!(status: next_status)
      skipped = receive_into_stock!(user: user) if next_status == "received"
      advanced = true
    end

    AdvanceResult.new(advanced: advanced, status: next_status, skipped: skipped)
  ensure
    @advancing = false
  end

  # Credits what each line still has to receive into stock as "in"
  # movements: the split's zones (one movement per zone), then the part's
  # first location (Part#fallback_storage_location) for whatever the split
  # doesn't cover, all of it when there's no split. What partial receipts
  # (#receive_line!) already brought in is left out, so nothing is counted
  # twice. Lines needing the fallback but with no location can't be recorded,
  # so their references are collected and returned rather than silently
  # dropped.
  #
  # Lines are loaded here with what each needs (rather than relying on a
  # caller's preload): #advance!'s row lock reloads the order, which drops any
  # association a controller had preloaded and turned receipt into an N+1.
  def receive_into_stock!(user:)
    skipped = []

    order_lines.includes(part: { part_storages: :storage_location }, allocations: :storage_location).each do |line|
      remaining = line.remaining_quantity
      next unless remaining.positive?

      portions = line.receipt_portions(line.received_quantity, remaining)
      skipped << line.part.reference if portions.any? { |location, _| location.nil? }
      portions.each { |location, quantity| credit_stock(line.part, location, quantity, user) if location }
      line.update_column(:received_quantity, line.quantity) if portions.all? { |location, _| location }
    end

    skipped
  end

  # A partial delivery: +quantity+ of +line+ comes into stock now (into the
  # line's split zones in order, else the part's first location, or +location+
  # when given), the order stays open for the rest. When every line has
  # arrived, the order steps on to "received" (crediting nothing more).
  # Raises ReceiptError when the order isn't open, the quantity is more than
  # what's left, or the part has nowhere to go.
  class ReceiptError < StandardError; end

  def receive_line!(line, quantity, user:, location: nil)
    with_lock do
      raise ReceiptError, I18n.t("errors.orders.not_open") unless status.in?(OPEN_STATUSES)

      line = order_lines.includes(:part, allocations: :storage_location).find(line.id)
      quantity = Quantity.normalize(quantity.to_d) if quantity
      raise ReceiptError, I18n.t("errors.orders.receipt_quantity", remaining: Quantity.format(line.remaining_quantity, line.part.unit)) if quantity.nil? || !quantity.positive? || quantity > line.remaining_quantity

      portions = location ? [ [ location, quantity ] ] : line.receipt_portions(line.received_quantity, quantity)
      raise ReceiptError, I18n.t("errors.orders.receipt_no_location", reference: line.part.reference) if portions.any? { |zone, _| zone.nil? }

      portions.each { |zone, amount| credit_stock(line.part, zone, amount, user) }
      line.update_column(:received_quantity, Quantity.sum(line.received_quantity, quantity))

      advance!(user: user) while order_lines.reload.all? { |each_line| !each_line.remaining_quantity.positive? } && status.in?(OPEN_STATUSES)
    end
    line
  end

  # "Fill from bags" on the order page: each line with no split yet gets one
  # full-quantity allocation at the bag its part already lives in
  # (#stocked_bag_for). Lines already split by hand are kept as they are.
  #
  # With +new_bags_in+ (a coded box, "New bags" on the order page), a line
  # whose part has no bag yet gets a new bag at the end of that box instead:
  # the part takes it (box & bag numbering: its IPN becomes the bag's code,
  # Part#claim_bag) and the line is stored there. All or nothing.
  #
  # Returns { assigned:, created:, kept:, without_bag: } line counts.
  def allocate_lines_to_bags!(new_bags_in: nil)
    raise ArgumentError, "new bags go in a box" if new_bags_in && !new_bags_in.box?

    counts = { assigned: 0, created: 0, kept: 0, without_bag: 0 }

    transaction do
      bag_plan_lines.each do |line, bag|
        if line.allocations.any?
          counts[:kept] += 1
        elsif bag
          line.allocations.create!(storage_location: bag, quantity: line.quantity)
          counts[:assigned] += 1
        elsif new_bags_in
          new_bag = new_bags_in.add_bags!(1).first
          line.part.update!(bag: new_bag)
          line.allocations.create!(storage_location: new_bag, quantity: line.quantity)
          counts[:created] += 1
        else
          counts[:without_bag] += 1
        end
      end
    end

    counts
  end

  # What #allocate_lines_to_bags! would do, for the "New bags" dialog:
  # { existing:, new:, kept: } line counts.
  def bag_plan
    plan = { existing: 0, new: 0, kept: 0 }
    bag_plan_lines.each do |line, bag|
      plan[line.allocations.any? ? :kept : (bag ? :existing : :new)] += 1
    end
    plan
  end

  def activity_label
    reference.presence || "##{id}"
  end

  private

  # Each line (in order) with the bag its part's units belong in, or nil.
  def bag_plan_lines
    order_lines.order(:id).includes(:allocations, part: [ :bag, { part_storages: { storage_location: :bag_occupant } } ])
      .map { |line| [ line, stocked_bag_for(line.part) ] }
  end

  # The bag a part's received units belong in: its own bag (box & bag
  # numbering), else the bag where it has the most stock. Bags another part
  # holds are left out, since stock can't go in there.
  def stocked_bag_for(part)
    return part.bag if part.bag

    part.part_storages
      .select { |storage| storage.quantity.positive? && storage.storage_location.bag? }
      .reject { |storage| (occupant = storage.storage_location.bag_occupant) && occupant.id != part.id }
      .max_by { |storage| [ storage.quantity, -storage.id ] }
      &.storage_location
  end

  def credit_stock(part, location, quantity, user)
    organization.stock_movements.create!(
      part: part, storage_location: location, user: user,
      movement_type: "in", quantity_delta: quantity, reason: "Received #{reference}"
    )
  end

  # Received and cancelled are terminal: re-opening a received order would let
  # #advance! credit its stock a second time. "received" itself is only reachable
  # through #advance!, which is what records the stock receipt.
  def status_transition_must_be_allowed
    if status_was.in?(%w[received cancelled])
      errors.add(:status, :order_status_final, status: I18n.t("order_statuses.#{status_was}"))
    elsif received? && !@advancing
      errors.add(:status, :received_only_by_marking)
    end
  end

  def supplier_must_belong_to_same_organization
    if supplier.present? && supplier.organization_id != organization_id
      errors.add(:supplier, :same_organization)
    end
  end
end
