class StockMovement < ApplicationRecord
  # Associations
  belongs_to :organization
  belongs_to :part
  belongs_to :storage_location
  belongs_to :user, optional: true
  # Set on the "out" movements a project build wrote.
  belongs_to :project_build, optional: true
  # The stocktake line that wrote this adjustment, if any.
  has_one :stocktake_line, dependent: :nullify

  # Constants
  MOVEMENT_TYPES = %w[in out adjustment].freeze

  # In the part's unit: whole for pieces, up to three decimals for a measure
  # (see Quantity).
  attribute :quantity_delta, Quantity::Type.new

  # Validations
  validates :movement_type, presence: true, inclusion: { in: MOVEMENT_TYPES }
  validates :quantity_delta, quantity: { other_than: 0, unit_of: :part }
  validate :quantity_delta_sign_matches_movement_type
  validate :storage_location_must_belong_to_same_organization
  validate :part_must_belong_to_same_organization
  validate :resulting_quantity_cannot_be_negative
  validate :bag_must_not_hold_another_part, if: -> { quantity_delta.to_f.positive? }

  # Scopes
  scope :recent, -> { order(created_at: :desc) }
  scope :of_type, ->(type) { where(movement_type: type) }
  scope :inbound, -> { where(movement_type: "in") }
  scope :outbound, -> { where(movement_type: "out") }
  scope :adjustments, -> { where(movement_type: "adjustment") }

  # Callbacks
  before_create :apply_to_part_storage
  after_create :part_follows_its_stock_into_bag, if: -> { quantity_delta.to_f.positive? }

  # Methods
  def in?
    movement_type == "in"
  end

  def out?
    movement_type == "out"
  end

  def adjustment?
    movement_type == "adjustment"
  end

  # "Undo" on the toast shown right after a movement: the person who wrote it
  # can reverse it for a short while, as a new movement (the ledger is
  # append-only), referenced "undo:<id>" so it happens once and consumption
  # leaves both out (PartConsumption).
  UNDO_WINDOW = 15.minutes
  UNDO_PREFIX = "undo:"

  class UndoError < StandardError; end

  scope :undo_rows, -> { where("stock_movements.reference LIKE ?", "#{UNDO_PREFIX}%") }

  def undoable_by?(user)
    user.present? && user_id == user.id && created_at > UNDO_WINDOW.ago && !transfer && project_build_id.nil? &&
      !reference.to_s.start_with?(UNDO_PREFIX) && !undone?
  end

  def undone?
    organization.stock_movements.exists?(reference: "#{UNDO_PREFIX}#{id}")
  end

  # Writes the reverse movement. Raises UndoError when it can't be undone, or
  # RecordInvalid when the stock is no longer there to take back.
  def undo!(user:)
    transaction do
      lock!
      raise UndoError, I18n.t("errors.stock_movements.cannot_undo") unless undoable_by?(user)

      organization.stock_movements.create!(
        part: part, storage_location: storage_location, user: user,
        movement_type: { "in" => "out", "out" => "in" }.fetch(movement_type, "adjustment"),
        quantity_delta: -quantity_delta,
        reason: "Undo: #{reason}".strip.first(1000),
        reference: "#{UNDO_PREFIX}#{id}"
      )
    end
  end

  private

  def quantity_delta_sign_matches_movement_type
    return if quantity_delta.nil?

    if movement_type == "in" && quantity_delta <= 0
      errors.add(:quantity_delta, :positive_for_incoming)
    elsif movement_type == "out" && quantity_delta >= 0
      errors.add(:quantity_delta, :negative_for_outgoing)
    end
  end

  def storage_location_must_belong_to_same_organization
    if storage_location.present? && storage_location.organization_id != organization_id
      errors.add(:storage_location, :same_organization)
    end
  end

  def part_must_belong_to_same_organization
    if part.present? && part.organization_id != organization_id
      errors.add(:part, :same_organization)
    end
  end

  # Numbered bags keep one component per bag: stock can't go into a bag that
  # holds another part's stock, or that is set aside for another part still
  # waiting for its delivery, or that an open order will fill for another
  # part. A bag its last part was emptied out of is free. Only stock going in
  # is checked, so units put in the wrong bag can always be taken out.
  def bag_must_not_hold_another_part
    return unless storage_location&.bag? && organization&.bags_enabled? && part && quantity_delta.to_d.positive?
    return if organization.bag_available_for?(storage_location, part)

    holder = organization.bag_holder_other_than(storage_location, part) || storage_location.bag_occupant
    errors.add(:storage_location, :bag_held_by, code: storage_location.code, part: holder&.name.to_s)
  end

  # Numbered bags: stock put in a bag makes it the part's bag when the part has
  # none, or has left its own bag empty (its units now live here). Whoever
  # last held this bag, emptied out of it, gives it up either way, so the bag
  # never points at a part that isn't in it.
  def part_follows_its_stock_into_bag
    return unless storage_location.bag? && organization.bags_enabled?
    return if part.bag_id == storage_location_id

    previous = storage_location.bag_occupant
    if previous && previous.id != part_id
      PartStorage.where(part: previous, storage_location: storage_location, quantity: 0).delete_all
      previous.release_bag!
    end
    return if part.bag_id && PartStorage.where(part_id: part_id, storage_location_id: part.bag_id).where("quantity > 0").exists?

    part.update_columns(bag_id: storage_location_id, bag_assigned_at: created_at)
  end

  # Fast, friendly pre-check so `valid?` and the common overdraw case report the
  # error up front. This read is advisory only — apply_to_part_storage does the
  # authoritative, race-safe enforcement below.
  def resulting_quantity_cannot_be_negative
    return if quantity_delta.nil? || part.nil? || storage_location.nil? || organization&.allow_negative_stock

    current_quantity = PartStorage.find_by(part: part, storage_location: storage_location)&.quantity || 0
    if current_quantity.to_d + quantity_delta.to_d < 0
      errors.add(:quantity_delta, :negative_stock)
    end
  end

  # Applies the delta to the PartStorage as a single atomic UPDATE, folding the
  # negative-stock guard into the statement's WHERE clause. Because the check and
  # the write are one statement, two concurrent "out" movements can't both read an
  # acceptable quantity and then both decrement past zero — whichever executes
  # second re-evaluates `quantity` and its guard matches no row. On overdraw the
  # update affects no rows, so we abort the create (rolling back the transaction).
  # It raises RecordInvalid, as the validation would have: `save` turns that into
  # false and `create!` callers rescue one error class for both overdraw paths,
  # where a plain `throw(:abort)` would surface as RecordNotSaved.
  def apply_to_part_storage
    part_storage = PartStorage.find_or_create_by!(part: part, storage_location: storage_location) do |ps|
      ps.quantity = 0
    end

    scope = PartStorage.where(id: part_storage.id)
    # Rounded like the column: SQLite adds decimals as floats (0.1 + 0.2).
    delta = BigDecimal(quantity_delta.to_s)
    scope = scope.where("ROUND(quantity + ?, #{Quantity::SCALE}) >= 0", delta) unless organization&.allow_negative_stock

    if scope.update_all([ "quantity = ROUND(quantity + ?, #{Quantity::SCALE})", delta ]).zero?
      errors.add(:quantity_delta, :negative_stock)
      raise ActiveRecord::RecordInvalid, self
    end
  end
end
