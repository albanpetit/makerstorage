class OrderLineAllocation < ApplicationRecord
  # A slice of an order line's received quantity destined for one storage zone.
  # Lets a received line be split across several zones (e.g. 50 in Drawer A,
  # 50 in Drawer B).

  # Associations
  belongs_to :order_line
  belongs_to :storage_location

  attribute :quantity, Quantity::Type.new

  # Validations
  validates :quantity, quantity: { greater_than: 0, unit_of: :part }
  validate :storage_location_must_belong_to_same_organization
  validate :bag_must_be_free_for_part, if: -> { will_save_change_to_storage_location_id? }

  private

  def part
    order_line&.part
  end

  # Numbered bags: the receipt would put the units in a bag that holds, waits
  # for, or is planned for another part, and fail then. Refused now instead.
  def bag_must_be_free_for_part
    return unless part && storage_location&.bag? && storage_location.organization_id == part.organization_id

    organization = part.organization
    return if organization.bag_available_for?(storage_location, part)

    holder = organization.bag_holder_other_than(storage_location, part) || storage_location.bag_occupant
    errors.add(:storage_location, :bag_held_by, code: storage_location.code, part: holder&.name.to_s)
  end

  def storage_location_must_belong_to_same_organization
    return unless order_line&.part && storage_location

    if storage_location.organization_id != order_line.part.organization_id
      errors.add(:storage_location, :same_organization)
    end
  end
end
