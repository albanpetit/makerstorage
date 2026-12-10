class OrderLine < ApplicationRecord
  # Associations
  belongs_to :order
  belongs_to :part
  # Target storage zones for the line's received quantity. Either empty (falls
  # back to the part's first location on receipt) or summing exactly to the
  # line quantity — enforced below by dropping a split the moment the quantity
  # changes, whichever code path changed it.
  has_many :allocations, class_name: "OrderLineAllocation", dependent: :destroy

  # In the part's unit (see Quantity).
  attribute :quantity, Quantity::Type.new
  # What already came into stock through partial receipts (Order#receive_line!),
  # the whole quantity once the order is received.
  attribute :received_quantity, Quantity::Type.new

  # Validations
  validates :quantity, quantity: { greater_than: 0, unit_of: :part }
  validates :unit_price, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validate :part_must_belong_to_same_organization
  validate :quantity_covers_what_was_received

  # Callbacks
  # A split sized for the old quantity no longer adds up; keeping it would credit
  # only the old amount on receipt. The line reverts to the fallback location
  # until a new split is set (which callers may do right after, in the same
  # transaction).
  after_update :clear_stale_allocations, if: :saved_change_to_quantity?

  # Methods

  # Box & bag numbering: once the line's units are sent to another bag than
  # the one its part took (by "New bags", say) before any of them went in, the
  # part follows its units: it takes that bag (its IPN becomes the bag's code)
  # and gives the empty one back, so the old bag is free again. Only when the
  # whole line goes to one bag the part can take; a split over several zones,
  # or a zone that isn't a free bag, leaves the part's bag alone.
  def follow_allocated_bag!
    return unless part.organization.ipn_generation_mode == "box_bag" && part.bag_unstocked?

    zones = allocations.reload.map(&:storage_location).uniq
    return unless zones.size == 1

    target = zones.first
    return if !target.bag? || target.id == part.bag_id

    part.update(bag: target)
  end

  def remaining_quantity
    [ Quantity.sum(quantity, -received_quantity.to_d), 0 ].max
  end

  # Where +amount+ units received after the first +offset+ go: the split's
  # zones in order (the received units fill them one after the other), then the
  # part's first location for whatever the split doesn't cover. Returns
  # [[StorageLocation or nil, quantity]], nil when the part has no location.
  def receipt_portions(offset, amount)
    portions = []
    skip = offset.to_d
    left = amount.to_d
    allocations.sort_by(&:id).each do |allocation|
      break unless left.positive?

      room = allocation.quantity.to_d - skip
      skip = [ skip - allocation.quantity.to_d, 0 ].max
      next unless room.positive?

      take = [ room, left ].min
      portions << [ allocation.storage_location, take ]
      left -= take
    end
    portions << [ part.fallback_storage_location, left ] if left.positive?
    portions
  end

  def subtotal
    return nil if unit_price.nil?
    quantity.to_d * unit_price
  end

  # The supplier's price for this line's quantity (price breaks), see
  # Part#order_unit_price.
  def default_unit_price
    part.order_unit_price(order.supplier_id, quantity)
  end

  # After a quantity change, moves a price that was the default for
  # +previous_quantity+ (or blank) to the default for the new quantity, so a
  # line follows the supplier's price breaks. A price typed by hand stays.
  def follow_price_breaks(previous_quantity)
    return unless part && order

    previous_default = previous_quantity.to_f.positive? ? part.order_unit_price(order.supplier_id, previous_quantity) : nil
    self.unit_price = default_unit_price if unit_price.nil? || unit_price == previous_default
  end

  def allocated_quantity
    Quantity.sum(allocations.map(&:quantity))
  end

  # True when the line's received quantity is fully distributed across zones.
  def fully_allocated?
    allocations.any? && allocated_quantity == quantity
  end

  private

  # Lowering a line below what already arrived would leave stock nobody
  # ordered.
  def quantity_covers_what_was_received
    return unless quantity && received_quantity.to_d.positive? && quantity.to_d < received_quantity.to_d

    errors.add(:quantity, :below_received, received: Quantity.format(received_quantity, part&.unit))
  end

  def part_must_belong_to_same_organization
    if part.present? && order.present? && part.organization_id != order.organization_id
      errors.add(:part, :same_organization)
    end
  end

  def clear_stale_allocations
    allocations.destroy_all
  end
end
