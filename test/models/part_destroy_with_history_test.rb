require "test_helper"

# Part#destroy_with_history!: deleting a part entered by mistake (e.g. supplies
# received with a purchase order) together with the history a plain #destroy
# refuses to drop.
class PartDestroyWithHistoryTest < ActiveSupport::TestCase
  setup do
    @user = create_user
    @org = @user.organizations.first
    @org.update!(ipn_generation_mode: "box_bag")
    @box = create_storage_location(organization: @org, name: "Rack B", location_type: "box", code: "B")
    @shelf = create_storage_location(organization: @org, name: "Shelf")
    @supplier = create_supplier(organization: @org)
  end

  def receive(part, quantity:, unit_price: 2, with_line_of: nil, into: @shelf)
    order = create_order(organization: @org, supplier: @supplier)
    line = order.order_lines.create!(part: part, quantity: quantity, unit_price: unit_price)
    line.allocations.create!(storage_location: into, quantity: quantity)
    if with_line_of
      other = order.order_lines.create!(part: with_line_of, quantity: 1, unit_price: 5)
      other.allocations.create!(storage_location: @shelf, quantity: 1)
    end
    order.recalculate_total!
    order.advance!(user: @user) until order.reload.received?
    order
  end

  test "a received part is refused by a plain destroy" do
    part = create_part(organization: @org)
    receive(part, quantity: 1)

    assert_not part.destroy
    assert part.reload.history?
  end

  test "deletes the part with its movements, stock rows and order lines, and recomputes the order total" do
    bag = @box.add_bags!(1).first
    sachets = create_part(organization: @org, name: "Antistatic bags")
    resistor = create_part(organization: @org, name: "Resistor", bag: nil)
    assert_equal bag, sachets.reload.bag
    order = receive(sachets, quantity: 1, unit_price: 20, with_line_of: resistor, into: bag)
    assert_equal 25, order.reload.total_amount.to_i
    assert_equal({ movements: 1, orders: 1, loans: 0, open_loans: 0 }, sachets.history_counts)

    assert_difference -> { Part.count } => -1, -> { OrderLine.count } => -1 do
      sachets.destroy_with_history!
    end

    assert_not StockMovement.exists?(part_id: sachets.id)
    assert_not PartStorage.exists?(part_id: sachets.id)
    assert_equal 5, order.reload.total_amount.to_i
    assert order.received?
    assert_equal [ resistor.id ], order.order_lines.pluck(:part_id)
    # The bag is free for the next part.
    assert_includes @org.free_bags, bag
    assert_equal "B-1", create_part(organization: @org).ipn
  end

  test "keeps other parts' stock and movements" do
    sachets = create_part(organization: @org)
    other = create_part(organization: @org)
    [ sachets, other ].each do |part|
      @org.stock_movements.create!(part: part, storage_location: @shelf, movement_type: "in", quantity_delta: 3)
    end

    sachets.destroy_with_history!

    assert_equal 3, PartStorage.find_by(part: other, storage_location: @shelf).quantity
    assert_equal 1, StockMovement.where(part: other).count
  end

  test "deletes the part's stocktake lines and settled loans" do
    part = create_part(organization: @org)
    @org.stock_movements.create!(part: part, storage_location: @shelf, movement_type: "in", quantity_delta: 2)
    loan = @org.loans.new(borrower_name: "Alice", due_on: Date.current + 7)
    loan.loan_lines.build(part: part, storage_location: @shelf, quantity: 1)
    loan.lend!(user: @user)
    loan.return_all!(user: @user)
    stocktake = @org.stocktakes.new(storage_location: @shelf)
    stocktake.save_with_generated_reference! { Stocktake.next_reference(@org) }
    stocktake.snapshot_stock!
    assert stocktake.stocktake_lines.exists?(part_id: part.id)

    assert_difference -> { Loan.count } => -1 do
      part.destroy_with_history!
    end
    assert_not StocktakeLine.exists?(part_id: part.id)
  end

  test "is refused while some of the part is out on a loan" do
    part = create_part(organization: @org)
    @org.stock_movements.create!(part: part, storage_location: @shelf, movement_type: "in", quantity_delta: 2)
    loan = @org.loans.new(borrower_name: "Alice", due_on: Date.current + 7)
    loan.loan_lines.build(part: part, storage_location: @shelf, quantity: 1)
    loan.lend!(user: @user)

    assert_equal 1, part.history_counts[:open_loans]
    assert_raises(Part::HistoryDeletionError) { part.destroy_with_history! }
    assert Part.exists?(part.id)
    assert_equal 2, StockMovement.where(part: part).count
  end

  test "logs one destroy event" do
    part = create_part(organization: @org)
    receive(part, quantity: 1)
    Current.user = @user

    assert_difference -> { ActivityEvent.where(action: "destroy", subject_type: "Part", subject_id: part.id).count } => 1 do
      part.destroy_with_history!
    end
  ensure
    Current.user = nil
  end
end
