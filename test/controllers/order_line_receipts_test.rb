require "test_helper"

# OrderLinesController#receive: partial deliveries from the order page and the
# scanner.
class OrderLineReceiptsTest < ActionDispatch::IntegrationTest
  setup do
    @user = create_user
    @org = @user.organizations.first
    @part = create_part(organization: @org)
    @zone = create_storage_location(organization: @org, name: "Drawer")
    @order = create_order(organization: @org, status: "shipped", reference: "PO-9")
    @line = @order.order_lines.create!(part: @part, quantity: 10)
    sign_in @user
  end

  test "receives part of a line into the zone picked and goes back to the scanner" do
    post receive_order_order_line_path(@order, @line), params: { quantity: "4", storage_location_id: @zone.id, return_to: "scan" }

    assert_redirected_to scan_path
    assert_equal 4, PartStorage.find_by!(part: @part, storage_location: @zone).quantity
    assert_equal 4, @line.reload.received_quantity
    assert_equal "shipped", @order.reload.status
  end

  test "refuses more than what's left with a message" do
    post receive_order_order_line_path(@order, @line), params: { quantity: "11", storage_location_id: @zone.id }

    assert_redirected_to order_path(@order)
    assert flash[:alert].present?
    assert_equal 0, @line.reload.received_quantity
  end

  test "can't use another organization's zone, and is refused to a viewer" do
    foreign_zone = create_storage_location(organization: create_organization)
    post receive_order_order_line_path(@order, @line), params: { quantity: "1", storage_location_id: foreign_zone.id }
    assert_response :not_found

    viewer = create_user
    OrganizationMembership.create!(organization: @org, user: viewer, role: "viewer")
    sign_in viewer
    assert_no_difference -> { StockMovement.count } do
      post receive_order_order_line_path(@order, @line), params: { quantity: "1", storage_location_id: @zone.id }
    end
  end

  test "the order page shows what arrived and what's to come" do
    @order.receive_line!(@line, 3, user: @user, location: @zone)

    get order_path(@order)
    line = JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])["props"]["order"]["lines"].sole
    assert_equal 3, line["received_quantity"]
    assert_equal 7, line["remaining_quantity"]
  end
end
