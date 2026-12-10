require "test_helper"

# Modular storage (Organization#bags_enabled): bags are numbered zones inside a
# coded box, one component each. The part's IPN never depends on its bag.
class BoxBagStorageTest < ActiveSupport::TestCase
  setup do
    # A signed-up user's own organization, so it has the owner updates need.
    @org = create_user.organizations.first
    @org.update!(bags_enabled: true)
    @box_a = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    @box_b = create_storage_location(organization: @org, name: "Box B", location_type: "box", code: "B")
  end

  def stock(part, bag, delta)
    @org.stock_movements.create!(part: part, storage_location: bag, movement_type: delta.positive? ? "in" : "out", quantity_delta: delta)
  end

  test "bags are numbered inside their box and coded from it" do
    bags = @box_a.add_bags!(3)

    assert_equal [ 1, 2, 3 ], bags.map(&:position)
    assert_equal %w[A-1 A-2 A-3], bags.map(&:code)
    assert_equal "Bag A-1", bags.first.name
    assert_equal [ "A-4" ], @box_a.add_bags!(1).map(&:code)
  end

  test "next_bag_codes gives each coded box the code of its next bag" do
    @box_a.add_bags!(3)
    create_storage_location(organization: @org, name: "Box without code", location_type: "box")
    create_storage_location(organization: create_organization, name: "Foreign box", location_type: "box", code: "Z")

    assert_equal({ @box_a => "A-4", @box_b => "B-1" }, StorageLocation.next_bag_codes(@org))
  end

  test "allocate_lines_to_bags! sends unsplit lines to their part's bag and keeps hand-made splits" do
    bag_1, bag_2, bag_3 = @box_a.add_bags!(3)
    bagged = create_part(organization: @org, name: "Bagged") # takes A-1
    assert_equal bag_1, bagged.bag
    # Stocked in a bag without holding it (e.g. before modular storage).
    loose = create_part(organization: @org, name: "Loose", skip_bag_claim: true)
    @org.update_columns(bags_enabled: false)
    stock(loose, bag_2, 2)
    stock(loose, bag_3, 5)
    @org.update_columns(bags_enabled: true)
    shelf = create_storage_location(organization: @org, location_type: "shelf")
    unbagged = create_part(organization: @org, name: "Shelf only", skip_bag_claim: true)
    stock(unbagged, shelf, 4)
    split = create_part(organization: @org, name: "Split", skip_bag_claim: true)

    order = create_order(organization: @org)
    lines = [ bagged, loose, unbagged, split ].to_h { |part| [ part, order.order_lines.create!(part: part, quantity: 10) ] }
    lines[split].allocations.create!(storage_location: shelf, quantity: 10)

    assert_equal({ assigned: 2, created: 0, kept: 1, without_bag: 1 }, order.allocate_lines_to_bags!)
    assert_equal [ [ bag_1.id, 10 ] ], lines[bagged].allocations.reload.map { |a| [ a.storage_location_id, a.quantity ] }
    assert_equal [ [ bag_3.id, 10 ] ], lines[loose].allocations.reload.map { |a| [ a.storage_location_id, a.quantity ] }
    assert_empty lines[unbagged].allocations.reload
    assert_equal [ shelf.id ], lines[split].allocations.reload.map(&:storage_location_id)
  end

  test "allocate_lines_to_bags! with a box gives every part without a bag a new one" do
    bag_1, = @box_a.add_bags!(1)
    bagged = create_part(organization: @org, name: "Bagged") # takes A-1
    assert_equal bag_1, bagged.bag
    bare = create_part(organization: @org, name: "Bare", skip_bag_claim: true)
    typed = create_part(organization: @org, name: "Typed IPN", ipn: "OLD-1")
    split = create_part(organization: @org, name: "Split", skip_bag_claim: true)
    shelf = create_storage_location(organization: @org, location_type: "shelf")

    order = create_order(organization: @org)
    lines = [ bagged, bare, typed, split ].to_h { |part| [ part, order.order_lines.create!(part: part, quantity: 10) ] }
    lines[split].allocations.create!(storage_location: shelf, quantity: 10)
    assert_equal({ existing: 1, new: 2, kept: 1 }, order.bag_plan)

    assert_equal({ assigned: 1, created: 2, kept: 1, without_bag: 0 }, order.allocate_lines_to_bags!(new_bags_in: @box_b))

    assert_equal [ bag_1.id ], lines[bagged].allocations.reload.map(&:storage_location_id)
    assert_equal "B-1", bare.reload.bag.code
    assert_equal [ "OLD-1", "B-2" ], [ typed.reload.ipn, typed.bag.code ]
    assert_equal [ [ bare.bag_id, 10 ] ], lines[bare].allocations.reload.map { |a| [ a.storage_location_id, a.quantity ] }
    assert_equal [ typed.bag_id ], lines[typed].allocations.reload.map(&:storage_location_id)
    assert_nil split.reload.bag
    assert_equal({ existing: 0, new: 0, kept: 4 }, order.bag_plan)
  end

  test "allocate_lines_to_bags! with a box is all or nothing" do
    good = create_part(organization: @org, name: "Good", skip_bag_claim: true)
    bad = create_part(organization: @org, name: "Bad", skip_bag_claim: true)
    bad.update_column(:name, "") # invalid now, so taking a bag fails
    order = create_order(organization: @org)
    order.order_lines.create!(part: good, quantity: 1)
    order.order_lines.create!(part: bad, quantity: 1)

    assert_raises(ActiveRecord::RecordInvalid) { order.allocate_lines_to_bags!(new_bags_in: @box_a) }
    assert_empty @box_a.children.reload
    assert_nil good.reload.bag
    assert_equal 0, OrderLineAllocation.count
  end

  test "allocate_lines_to_bags! skips a bag another part holds" do
    bag_1, bag_2 = @box_a.add_bags!(2)
    holder = create_part(organization: @org, name: "Holder") # takes A-1
    assert_equal bag_1, holder.bag
    part = create_part(organization: @org, name: "Former occupant", skip_bag_claim: true)
    @org.update_columns(bags_enabled: false)
    stock(part, bag_1, 8)
    stock(part, bag_2, 1)
    @org.update_columns(bags_enabled: true)

    order = create_order(organization: @org)
    line = order.order_lines.create!(part: part, quantity: 3)
    order.allocate_lines_to_bags!

    assert_equal [ bag_2.id ], line.allocations.reload.map(&:storage_location_id)
  end

  test "a bag must sit in a box that has a code" do
    shelf = create_storage_location(organization: @org, location_type: "shelf")
    bag = @org.storage_locations.build(location_type: "bag", parent: shelf)
    assert_not bag.valid?
    assert_includes bag.errors[:parent].join, "must be a box"

    uncoded = create_storage_location(organization: @org, location_type: "box")
    bag = @org.storage_locations.build(location_type: "bag", parent: uncoded)
    assert_not bag.valid?
    assert_includes bag.errors[:parent].join, "needs a code"
  end

  test "a box holding bags keeps its code, and renaming it renames its bags but no IPN" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)
    ipn = part.reload.ipn
    assert_equal bag, part.bag

    assert_not @box_a.update(code: "")
    assert @box_a.update(code: "Z")

    assert_equal "Z-1", bag.reload.code
    assert_equal ipn, part.reload.ipn
  end

  test "a new part takes the first free bag, box by box, and keeps its own IPN" do
    @box_b.add_bags!(1)
    @box_a.add_bags!(2)

    first = create_part(organization: @org)
    second = create_part(organization: @org)
    third = create_part(organization: @org)

    assert_equal %w[A-1 A-2 B-1], [ first, second, third ].map { |part| part.reload.bag.code }
    assert_equal %w[MS-00001 MS-00002 MS-00003], [ first, second, third ].map(&:ipn)
    assert_not_nil first.bag_assigned_at
  end

  test "a typed IPN doesn't stop a new part from taking a bag" do
    @box_a.add_bags!(1)
    part = create_part(organization: @org, ipn: "MINE-1")

    assert_equal [ "A-1", "MINE-1" ], [ part.reload.bag.code, part.ipn ]
  end

  test "with no free bag a new part is created without a bag, IPN as usual" do
    part = create_part(organization: @org)

    assert_nil part.bag
    assert_equal "MS-00001", part.ipn
  end

  test "a part that hasn't been stocked yet keeps its bag" do
    @box_a.add_bags!(1)
    create_part(organization: @org)

    assert_empty @org.free_bags
    assert_nil create_part(organization: @org).bag
  end

  test "an emptied bag is free again and goes to the next new part" do
    bag = @box_a.add_bags!(1).first
    old = create_part(organization: @org)
    stock(old, bag, 10)
    assert_empty @org.free_bags

    stock(old, bag, -10)
    assert_equal [ bag ], @org.free_bags.to_a
    # Free right away: the old part is no longer in it...
    assert_nil old.reload.current_bag
    old_ipn = old.ipn

    new_part = create_part(organization: @org)

    assert_equal bag, new_part.reload.bag
    assert_nil old.reload.bag
    assert_equal old_ipn, old.ipn
    # ...and its empty stock row in the bag goes away.
    assert_not PartStorage.exists?(part: old, storage_location: bag)
  end

  test "a bag left empty because the part's stock went to another bag is free again" do
    reserved, = @box_a.add_bags!(1)
    elsewhere, = @box_b.add_bags!(1)
    part = create_part(organization: @org) # takes A-1, never stocked there
    assert_equal reserved, part.bag
    stock(part, elsewhere, 10)

    assert_includes @org.free_bags, reserved
    assert_not_includes @org.free_bags, elsewhere
  end

  test "an unstocked bag stays held while the part's stock sits outside bags" do
    @box_a.add_bags!(1)
    part = create_part(organization: @org)
    stock(part, create_storage_location(organization: @org, location_type: "shelf"), 10)

    assert_empty @org.free_bags
  end

  test "a part whose order line goes to another bag before any receipt follows it" do
    reserved, = @box_a.add_bags!(1)
    order = create_order(organization: @org)
    part = create_part(organization: @org, skip_bag_claim: true)
    line = order.order_lines.create!(part: part, quantity: 10)
    order.allocate_lines_to_bags!(new_bags_in: @box_b) # part takes B-1
    taken = part.reload.bag
    assert_equal "B-1", taken.code
    ipn = part.ipn

    target = reserved # A-1, free
    line.allocations.destroy_all
    line.allocations.create!(storage_location: target, quantity: 10)
    line.follow_allocated_bag!

    assert_equal [ target, ipn ], [ part.reload.bag, part.ipn ]
    assert_includes @org.free_bags, taken
  end

  test "a part keeps its bag when its line is split or sent outside bags, or once stocked there" do
    own, other = @box_a.add_bags!(2)
    part = create_part(organization: @org) # A-1
    shelf = create_storage_location(organization: @org, location_type: "shelf")
    line = create_order(organization: @org).order_lines.create!(part: part, quantity: 10)

    line.allocations.create!(storage_location: shelf, quantity: 10)
    line.follow_allocated_bag!
    assert_equal own, part.reload.bag

    line.allocations.destroy_all
    line.allocations.create!(storage_location: other, quantity: 4)
    line.allocations.create!(storage_location: shelf, quantity: 6)
    line.follow_allocated_bag!
    assert_equal own, part.reload.bag

    stock(part, own, 1)
    line.allocations.destroy_all
    line.allocations.create!(storage_location: other, quantity: 10)
    line.follow_allocated_bag!
    assert_equal own, part.reload.bag
  end

  test "an order line can't be stored in a bag another part holds" do
    own, held = @box_a.add_bags!(2)
    part = create_part(organization: @org) # A-1
    holder = create_part(organization: @org) # A-2, waiting for its delivery
    assert_equal held, holder.bag
    line = create_order(organization: @org).order_lines.create!(part: part, quantity: 10)

    allocation = line.allocations.build(storage_location: held, quantity: 10)
    assert_not allocation.valid?
    assert allocation.errors.added?(:storage_location, :bag_held_by, code: "A-2", part: holder.name)

    assert_equal own, part.reload.bag
    assert_equal held, holder.reload.bag
  end

  test "restocking a bag before it's reused keeps it with its part" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)
    stock(part, bag, 5)
    stock(part, bag, -5)
    stock(part, bag, 3)

    assert_empty @org.free_bags
  end

  test "a bag still holding another part's stock is never free" do
    bag1, bag2 = @box_a.add_bags!(2)
    first = create_part(organization: @org)
    second = create_part(organization: @org)
    stock(first, bag1, 5)
    # The first part's stock lands in the second's bag before the second gives it up.
    second.update!(bag: nil)
    @org.update!(bags_enabled: false)
    stock(first, bag2, 5)
    @org.update!(bags_enabled: true)

    assert_empty @org.free_bags
    assert_nil create_part(organization: @org).bag
    # The part whose stock is there can still take it.
    assert_includes @org.free_bags(for_part: first).to_a, bag2
  end

  test "stock can't go into a bag another part holds" do
    bag1, bag2 = @box_a.add_bags!(2)
    first = create_part(organization: @org)
    create_part(organization: @org)

    movement = @org.stock_movements.build(part: first, storage_location: bag2, movement_type: "in", quantity_delta: 3)
    assert_not movement.valid?
    assert_includes movement.errors[:storage_location].join, "A-2"

    assert @org.stock_movements.build(part: first, storage_location: bag1, movement_type: "in", quantity_delta: 3).valid?
  end

  test "picking an occupied bag is refused" do
    bag = @box_a.add_bags!(1).first
    create_part(organization: @org)
    other = create_part(organization: @org)

    other.bag = bag
    assert_not other.valid?
    assert_includes other.errors[:bag].join, "already holding another part"
  end

  test "a bag from another organization is refused" do
    other_org = create_organization(bags_enabled: true)
    foreign_box = create_storage_location(organization: other_org, location_type: "box", code: "A")
    foreign_bag = foreign_box.add_bags!(1).first

    part = create_part(organization: @org)
    part.bag = foreign_bag
    assert_not part.valid?
    assert_includes part.errors[:bag].join, "must be a bag of this organization"
  end

  test "bags of another organization are never offered" do
    other_org = create_organization(bags_enabled: true)
    create_storage_location(organization: other_org, location_type: "box", code: "A").add_bags!(2)

    assert_empty @org.free_bags
    assert_nil create_part(organization: @org).bag
  end

  test "moving a part to another bag keeps its IPN" do
    bag1, bag2 = @box_a.add_bags!(2)
    part = create_part(organization: @org, bag: bag1)
    ipn = part.reload.ipn

    part.update!(bag: bag2)
    assert_equal [ bag2, ipn ], [ part.reload.bag, part.ipn ]
    assert_includes @org.free_bags, bag1

    part.update!(bag: nil)
    assert_equal ipn, part.reload.ipn
  end

  test "deleting a bag releases its part, which keeps its IPN" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)

    bag.destroy!

    assert_nil part.reload.bag_id
    assert_equal "MS-00001", part.ipn
  end

  test "without modular storage a new part takes no bag" do
    org = create_organization
    create_storage_location(organization: org, location_type: "box", code: "A").add_bags!(1)

    part = create_part(organization: org)
    assert_nil part.bag
    assert_match(/\AMS-/, part.ipn)
  end

  test "stock put in a bag makes it the bag of a part that has none, or left its own empty" do
    bag1, bag2 = @box_a.add_bags!(2)
    part = create_part(organization: @org, skip_bag_claim: true)

    stock(part, bag1, 5)
    assert_equal bag1, part.reload.bag

    stock(part, bag1, -5)
    stock(part, bag2, 3)
    assert_equal bag2, part.reload.bag
    assert_includes @org.free_bags, bag1
  end

  test "stock put in a second bag leaves a part in the bag it still fills" do
    bag1, bag2 = @box_a.add_bags!(2)
    part = create_part(organization: @org, skip_bag_claim: true)
    stock(part, bag1, 5)

    stock(part, bag2, 3)

    assert_equal bag1, part.reload.bag
  end

  test "stock put in an emptied bag takes it from the part that left it" do
    bag = @box_a.add_bags!(1).first
    old = create_part(organization: @org)
    stock(old, bag, 4)
    stock(old, bag, -4)
    newcomer = create_part(organization: @org, skip_bag_claim: true)

    stock(newcomer, bag, 2)

    assert_equal bag, newcomer.reload.bag
    assert_nil old.reload.bag
    assert_not PartStorage.exists?(part: old, storage_location: bag)
  end

  test "stock can't go into a bag set aside for a part still waiting for it" do
    bag = @box_a.add_bags!(1).first
    create_part(organization: @org) # takes A-1, not stocked yet
    other = create_part(organization: @org, skip_bag_claim: true)

    movement = @org.stock_movements.build(part: other, storage_location: bag, movement_type: "in", quantity_delta: 1)
    assert_not movement.valid?
    assert_includes movement.errors[:storage_location].join, "A-1"
  end

  test "changing the bag separator recodes the bags, not the IPNs" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)

    @org.update!(bag_separator: ".")

    assert_equal "A.1", bag.reload.code
    assert_equal "MS-00001", part.reload.ipn
  end

  test "changing the IPN separator leaves the bags alone" do
    bag = @box_a.add_bags!(1).first

    @org.update!(ipn_separator: ".")

    assert_equal "A-1", bag.reload.code
  end

  test "renaming a box onto another zone's codes is refused" do
    @box_a.add_bags!(1)
    create_storage_location(organization: @org, name: "Drawer", location_type: "drawer", code: "C-1")

    assert_not @box_a.update(code: "C")
    assert_includes @box_a.errors[:code].join, "C-1"
  end

  test "a bag code may equal a part's IPN" do
    @box_a.add_bags!(1)
    create_part(organization: @org, ipn: "c-1")

    assert @box_a.update(code: "C")
  end

  test "changing the bag separator onto codes already in use is refused" do
    @box_a.add_bags!(1)
    create_storage_location(organization: @org, name: "Drawer", location_type: "drawer", code: "A.1")

    assert_not @org.update(bag_separator: ".")
    assert_includes @org.errors[:bag_separator].join, "A.1"
    assert_equal "A-1", @box_a.children.bags.first.code
  end

  test "reassigning IPNs numbers every part, bag or not, and moves no bag" do
    bag = @box_a.add_bags!(1).first
    @org.update!(ipn_generation_mode: "manual")
    in_bag = create_part(organization: @org, ipn: "A-1")
    stock(in_bag, bag, 2)
    loose = create_part(organization: @org, ipn: "OLD", skip_bag_claim: true)
    @org.update!(ipn_generation_mode: "incremental")

    assert_equal 2, @org.reassign_ipns!

    assert_equal [ "MS-00001", bag ], [ in_bag.reload.ipn, in_bag.bag ]
    assert_equal [ "MS-00002", nil ], [ loose.reload.ipn, loose.bag ]
  end

  test "the reassignment plan shows the changes without writing them" do
    @org.update!(ipn_generation_mode: "manual")
    part = create_part(organization: @org, ipn: "A-1")
    @org.update!(ipn_generation_mode: "incremental")

    entry = @org.ipn_reassignment_plan[:entries].sole

    assert_equal [ "A-1", "MS-00001", true ], entry.values_at(:from, :to, :changed)
    assert_equal "A-1", part.reload.ipn
  end
  test "a bag the part was moved out of is no longer listed as one of its locations" do
    bag_1, bag_2 = @box_a.add_bags!(2)
    part = create_part(organization: @org, name: "MOSFET") # takes A-1
    stock(part, bag_1, 16)
    stock(part, bag_1, -16)
    stock(part, bag_2, 16)
    part.reload

    assert_equal bag_2, part.bag
    assert_equal [ bag_2 ], part.listed_part_storages.map(&:storage_location)
    assert_equal bag_2, part.fallback_storage_location
    assert_equal [ bag_1, bag_2 ], part.part_storages.order(:id).map(&:storage_location), "the empty row stays for the ledger"
  end

  test "a part out of stock lists the zones it was kept in, not the bags it left" do
    bag = @box_a.add_bags!(1).first
    drawer = create_storage_location(organization: @org, name: "Drawer")
    part = create_part(organization: @org, name: "Diode", skip_bag_claim: true)
    stock(part, bag, 3)
    stock(part, drawer, 2)
    stock(part, bag, -3)
    stock(part, drawer, -2)
    part.reload

    assert_equal [ drawer ], part.listed_part_storages.map(&:storage_location)
    assert_equal drawer, part.fallback_storage_location
  end

  test "stock can't go back into an emptied bag that now holds another part's units" do
    shelf = create_storage_location(organization: @org, location_type: "shelf")
    own, left = @box_a.add_bags!(2)
    stayer = create_part(organization: @org, bag: own)
    stock(stayer, own, 2)
    mover = create_part(organization: @org, bag: left)
    stock(mover, left, 3)
    stock(mover, left, -3)
    stock(mover, shelf, 3)

    # Some of the stayer's units go into the bag the mover left: the mover
    # gives it up, the stayer keeps its own bag.
    stock(stayer, left, 1)
    assert_nil mover.reload.bag
    assert_equal own, stayer.reload.bag

    error = assert_raises(ActiveRecord::RecordInvalid) { stock(mover, left, 1) }
    assert_match "A-2", error.message
    assert_equal [ stayer.id ], PartStorage.where(storage_location: left).where("quantity > 0").pluck(:part_id)
  end

  test "units put in another part's bag can still be taken out" do
    bag = @box_a.add_bags!(1).first
    holder = create_part(organization: @org, bag: bag)
    stock(holder, bag, 2)
    stray = create_part(organization: @org, skip_bag_claim: true)
    @org.update_columns(bags_enabled: false)
    stock(stray, bag, 4)
    @org.update_columns(bags_enabled: true)

    assert_difference -> { PartStorage.find_by(part: stray, storage_location: bag).quantity }, -4 do
      stock(stray, bag, -4)
    end
  end

  test "a bag stays with its part while its units are out on loan" do
    bag = @box_a.add_bags!(2).first
    tool = create_part(organization: @org, bag: bag)
    stock(tool, bag, 1)
    loan = @org.loans.new(borrower_name: "Sam", due_on: Date.current + 7)
    loan.loan_lines.new(part: tool, storage_location: bag, quantity: 1)
    loan.lend!(user: nil)

    assert_equal [ "A-2" ], @org.free_bags.pluck(:code)
    assert_equal bag, tool.reload.current_bag
    assert_equal "A-2", create_part(organization: @org).bag.code

    loan.return_all!(user: nil)
    assert_equal bag, tool.reload.bag
    assert_equal 1, PartStorage.find_by(part: tool, storage_location: bag).quantity
  end

  test "a bag an open order will fill for a part isn't free for another" do
    bag = @box_a.add_bags!(2).first
    ordered = create_part(organization: @org, skip_bag_claim: true)
    order = create_order(organization: @org)
    line = order.order_lines.create!(part: ordered, quantity: 5)
    line.allocations.create!(storage_location: bag, quantity: 5)

    assert_equal [ "A-2" ], @org.free_bags.pluck(:code)
    assert_includes @org.free_bags(for_part: ordered).pluck(:code), "A-1"
    assert_equal "A-2", create_part(organization: @org).bag.code

    other = create_part(organization: @org, skip_bag_claim: true)
    error = assert_raises(ActiveRecord::RecordInvalid) { stock(other, bag, 1) }
    assert_match ordered.name, error.message
    second = create_order(organization: @org).order_lines.create!(part: other, quantity: 1)
    assert_not second.allocations.build(storage_location: bag, quantity: 1).valid?

    order.update_columns(status: "cancelled")
    assert_includes @org.free_bags.pluck(:code), "A-1"
  end
end
