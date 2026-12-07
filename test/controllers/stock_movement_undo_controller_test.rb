require "test_helper"

class StockMovementUndoControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = create_user
    @org = @user.organizations.first
    @part = create_part(organization: @org)
    @zone = create_storage_location(organization: @org)
    sign_in @user
  end

  test "recording a movement hands its id to the undo toast, and undo reverses it" do
    post stock_movements_path, params: { stock_movement: { part_id: @part.id, storage_location_id: @zone.id, movement_type: "in", quantity: "6" } }
    movement = StockMovement.last
    assert_equal movement.id, flash[:undo_movement]

    post undo_stock_movement_path(movement)

    assert_equal 0, PartStorage.find_by!(part: @part, storage_location: @zone).quantity
    assert_equal I18n.t("flash.stock_movements.movement_undone"), flash[:notice]
  end

  test "someone else's movement can't be undone, nor another organization's" do
    movement = @org.stock_movements.create!(part: @part, storage_location: @zone, movement_type: "in", quantity_delta: 3, user: create_user)

    assert_no_difference -> { StockMovement.count } do
      post undo_stock_movement_path(movement)
    end
    assert flash[:alert].present?

    foreign_org = create_organization
    foreign = foreign_org.stock_movements.create!(part: create_part(organization: foreign_org), storage_location: create_storage_location(organization: foreign_org), movement_type: "in", quantity_delta: 1, user: @user)
    post undo_stock_movement_path(foreign)
    assert_response :not_found
  end
end
