require "test_helper"

class StockMovementUndoTest < ActiveSupport::TestCase
  setup do
    @org = create_organization
    @user = create_user
    @part = create_part(organization: @org)
    @zone = create_storage_location(organization: @org)
    @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "in", quantity_delta: 10)
  end

  def stock = PartStorage.find_by!(part: @part, storage_location: @zone).quantity

  test "undo writes the reverse movement once" do
    out = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "out", quantity_delta: -4, user: @user, reason: "Used")

    reverse = out.undo!(user: @user)

    assert_equal "in", reverse.movement_type
    assert_equal 4, reverse.quantity_delta
    assert_equal "undo:#{out.id}", reverse.reference
    assert_equal 10, stock
    assert_raises(StockMovement::UndoError) { out.undo!(user: @user) }
    assert_raises(StockMovement::UndoError) { reverse.undo!(user: @user) }
  end

  test "only the author, within the window, and never a transfer" do
    other = create_user
    movement = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "in", quantity_delta: 2, user: @user)

    assert_not movement.undoable_by?(other)
    travel_to(16.minutes.from_now) { assert_not movement.undoable_by?(@user) }

    transfer = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "in", quantity_delta: 1, user: @user, transfer: true)
    assert_not transfer.undoable_by?(@user)
  end

  test "undoing an entry whose stock is gone is refused and writes nothing" do
    entry = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "in", quantity_delta: 5, user: @user)
    @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "out", quantity_delta: -15)

    assert_no_difference -> { StockMovement.count } do
      assert_raises(ActiveRecord::RecordInvalid) { entry.undo!(user: @user) }
    end
  end

  test "an undone use isn't consumption" do
    out = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "out", quantity_delta: -4, user: @user)
    kept = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "out", quantity_delta: -1, user: @user)
    out.undo!(user: @user)

    assert_equal [ kept.id ], PartConsumption.new(@org).send(:movements).where(part: @part).pluck(:id)
  end
end
