require "test_helper"

# Partial deliveries: Order#receive_line! and how #receive_into_stock! leaves
# out what already arrived.
class OrderPartialReceiptTest < ActiveSupport::TestCase
  setup do
    @org = create_organization
    @user = create_user
    @part = create_part(organization: @org)
    @drawer_a = create_storage_location(organization: @org, name: "Drawer A")
    @drawer_b = create_storage_location(organization: @org, name: "Drawer B")
    @org.stock_movements.create!(part: @part, storage_location: @drawer_a, movement_type: "in", quantity_delta: 1)
    @order = create_order(organization: @org, status: "shipped", reference: "PO-1")
    @line = @order.order_lines.create!(part: @part, quantity: 100)
  end

  def stock(location)
    PartStorage.find_by(part: @part, storage_location: location)&.quantity || 0
  end

  test "receiving part of a line credits it once and keeps the order open" do
    @order.receive_line!(@line, 40, user: @user)

    assert_equal 41, stock(@drawer_a)
    assert_equal 40, @line.reload.received_quantity
    assert_equal 60, @line.remaining_quantity
    assert_equal "shipped", @order.reload.status

    @order.advance!(user: @user)

    assert_equal "received", @order.reload.status
    assert_equal 101, stock(@drawer_a), "receiving the order adds only the 60 still to come"
    assert_equal 100, @line.reload.received_quantity
  end

  test "partial receipts fill the line's split in order" do
    @line.allocations.create!(storage_location: @drawer_a, quantity: 30)
    @line.allocations.create!(storage_location: @drawer_b, quantity: 70)

    @order.receive_line!(@line, 50, user: @user)
    assert_equal 31, stock(@drawer_a)
    assert_equal 20, stock(@drawer_b)

    @order.advance!(user: @user)
    assert_equal 31, stock(@drawer_a)
    assert_equal 70, stock(@drawer_b)
  end

  test "a zone picked for the receipt wins over the split" do
    @order.receive_line!(@line, 10, user: @user, location: @drawer_b)

    assert_equal 10, stock(@drawer_b)
  end

  test "receiving the last units of every line receives the order, crediting nothing more" do
    other = @order.order_lines.create!(part: create_part(organization: @org), quantity: 5)
    @org.stock_movements.create!(part: other.part, storage_location: @drawer_b, movement_type: "in", quantity_delta: 1)
    @order.receive_line!(@line, 100, user: @user)

    assert_difference -> { StockMovement.count } => 1 do
      @order.receive_line!(other, 5, user: @user)
    end

    assert_equal "received", @order.reload.status
    assert_equal 101, stock(@drawer_a)
  end

  test "a pending order steps through shipped when everything arrived" do
    order = create_order(organization: @org, status: "pending")
    line = order.order_lines.create!(part: @part, quantity: 3)

    order.receive_line!(line, 3, user: @user)

    assert_equal "received", order.reload.status
    assert_equal 4, stock(@drawer_a)
  end

  test "refuses more than what's left, nothing, or a closed order, writing nothing" do
    @order.receive_line!(@line, 90, user: @user)

    assert_no_difference -> { StockMovement.count } do
      assert_raises(Order::ReceiptError) { @order.receive_line!(@line, 11, user: @user) }
      assert_raises(Order::ReceiptError) { @order.receive_line!(@line, 0, user: @user) }
      assert_raises(Order::ReceiptError) { @order.receive_line!(@line, nil, user: @user) }
    end

    cancelled = create_order(organization: @org, status: "pending")
    line = cancelled.order_lines.create!(part: @part, quantity: 2)
    cancelled.update!(status: "cancelled")
    assert_raises(Order::ReceiptError) { cancelled.receive_line!(line, 1, user: @user) }
  end

  test "refuses a part with nowhere to go" do
    homeless = @order.order_lines.create!(part: create_part(organization: @org), quantity: 4)

    assert_no_difference -> { StockMovement.count } do
      assert_raises(Order::ReceiptError) { @order.receive_line!(homeless, 2, user: @user) }
    end
  end

  test "a line can't drop below what was received" do
    @order.receive_line!(@line, 40, user: @user)

    assert_not @line.reload.update(quantity: 30)
    assert @line.errors[:quantity].any?
  end
end
