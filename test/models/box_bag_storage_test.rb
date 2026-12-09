require "test_helper"

# Box & bag numbering (Organization ipn_generation_mode "box_bag"): bags are
# numbered zones inside a coded box, and a part's IPN is the code of its bag.
class BoxBagStorageTest < ActiveSupport::TestCase
  setup do
    # A signed-up user's own organization, so it has the owner updates need.
    @org = create_user.organizations.first
    @org.update!(ipn_generation_mode: "box_bag")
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
    # Stocked in a bag without holding it (e.g. before box & bag numbering).
    loose = create_part(organization: @org, name: "Loose", skip_bag_claim: true)
    @org.update_columns(ipn_generation_mode: "manual")
    stock(loose, bag_2, 2)
    stock(loose, bag_3, 5)
    @org.update_columns(ipn_generation_mode: "box_bag")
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
    assert_equal [ "B-1", "B-1" ], [ bare.reload.ipn, bare.bag.code ]
    assert_equal [ "B-2", "B-2" ], [ typed.reload.ipn, typed.bag.code ]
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
    @org.update_columns(ipn_generation_mode: "manual")
    stock(part, bag_1, 8)
    stock(part, bag_2, 1)
    @org.update_columns(ipn_generation_mode: "box_bag")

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

  test "a box holding bags keeps its code, and renaming it renames its bags and their parts' IPNs" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)
    assert_equal "A-1", part.reload.ipn

    assert_not @box_a.update(code: "")
    assert @box_a.update(code: "Z")

    assert_equal "Z-1", bag.reload.code
    assert_equal "Z-1", part.reload.ipn
  end

  test "a new part takes the first free bag, box by box, and its code as IPN" do
    @box_b.add_bags!(1)
    @box_a.add_bags!(2)

    first = create_part(organization: @org)
    second = create_part(organization: @org)
    third = create_part(organization: @org)

    assert_equal %w[A-1 A-2 B-1], [ first, second, third ].map { |part| part.reload.ipn }
    assert_equal "A-1", first.bag.code
    assert_not_nil first.bag_assigned_at
  end

  test "with no free bag a new part is created without an IPN" do
    part = create_part(organization: @org)

    assert_nil part.bag
    assert_nil part.ipn
  end

  test "a part that hasn't been stocked yet keeps its bag" do
    @box_a.add_bags!(1)
    create_part(organization: @org)

    assert_empty @org.free_bags
    assert_nil create_part(organization: @org).ipn
  end

  test "an emptied bag is free again and goes to the next new part" do
    bag = @box_a.add_bags!(1).first
    old = create_part(organization: @org)
    stock(old, bag, 10)
    assert_empty @org.free_bags

    stock(old, bag, -10)
    assert_equal [ bag ], @org.free_bags.to_a
    # The old part keeps its bag until another part takes it...
    assert_equal "A-1", old.reload.ipn

    new_part = create_part(organization: @org)

    assert_equal "A-1", new_part.reload.ipn
    assert_nil old.reload.bag
    assert_nil old.ipn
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
    assert_equal "B-1", part.ipn

    target = reserved # A-1, free
    line.allocations.destroy_all
    line.allocations.create!(storage_location: target, quantity: 10)
    line.follow_allocated_bag!

    assert_equal [ target, "A-1" ], [ part.reload.bag, part.ipn ]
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

  test "a part doesn't follow its line into a bag another part holds" do
    own, held = @box_a.add_bags!(2)
    part = create_part(organization: @org) # A-1
    holder = create_part(organization: @org) # A-2
    assert_equal held, holder.bag
    line = create_order(organization: @org).order_lines.create!(part: part, quantity: 10)
    line.allocations.create!(storage_location: held, quantity: 10)

    line.follow_allocated_bag!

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
    @org.update!(ipn_generation_mode: "incremental")
    stock(first, bag2, 5)
    @org.update!(ipn_generation_mode: "box_bag")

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
    other_org = create_organization(ipn_generation_mode: "box_bag")
    foreign_box = create_storage_location(organization: other_org, location_type: "box", code: "A")
    foreign_bag = foreign_box.add_bags!(1).first

    part = create_part(organization: @org)
    part.bag = foreign_bag
    assert_not part.valid?
    assert_includes part.errors[:bag].join, "must be a bag of this organization"
  end

  test "bags of another organization are never offered" do
    other_org = create_organization(ipn_generation_mode: "box_bag")
    create_storage_location(organization: other_org, location_type: "box", code: "A").add_bags!(2)

    assert_empty @org.free_bags
    assert_nil create_part(organization: @org).ipn
  end

  test "moving a part to another bag changes its IPN" do
    bag1, bag2 = @box_a.add_bags!(2)
    part = create_part(organization: @org, bag: bag1)
    assert_equal "A-1", part.reload.ipn

    part.update!(bag: bag2)
    assert_equal "A-2", part.reload.ipn
    assert_includes @org.free_bags, bag1

    part.update!(bag: nil)
    assert_nil part.reload.ipn
  end

  test "deleting a bag releases its part" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)

    bag.destroy!

    assert_nil part.reload.bag_id
    assert_nil part.ipn
  end

  test "other numbering modes ignore bags" do
    org = create_organization
    create_storage_location(organization: org, location_type: "box", code: "A").add_bags!(1)

    part = create_part(organization: org)
    assert_nil part.bag
    assert_match(/\AMS-/, part.ipn)
  end

  test "changing the separator recodes the bags and their parts" do
    bag = @box_a.add_bags!(1).first
    part = create_part(organization: @org)

    @org.update!(ipn_separator: ".")

    assert_equal "A.1", bag.reload.code
    assert_equal "A.1", part.reload.ipn
  end

  test "renaming a box onto codes another part already has as IPN is refused" do
    bag = @box_a.add_bags!(1).first
    occupant = create_part(organization: @org)
    other = create_part(organization: @org, ipn: "b-1")

    assert_not @box_a.update(code: "B")
    assert_includes @box_a.errors[:code].join, "B-1"
    assert_equal "A-1", bag.reload.code
    assert_equal "A-1", occupant.reload.ipn
    assert_equal "b-1", other.reload.ipn
  end

  test "renaming a box onto another zone's codes is refused" do
    @box_a.add_bags!(1)
    create_storage_location(organization: @org, name: "Drawer", location_type: "drawer", code: "C-1")

    assert_not @box_a.update(code: "C")
    assert_includes @box_a.errors[:code].join, "C-1"
  end

  test "changing the separator onto codes already in use is refused" do
    @box_a.add_bags!(1)
    create_part(organization: @org)
    create_storage_location(organization: @org, name: "Drawer", location_type: "drawer", code: "A.1")

    assert_not @org.update(ipn_separator: ".")
    assert_includes @org.errors[:ipn_separator].join, "A.1"
    assert_equal "A-1", @box_a.children.bags.first.code
  end

  test "reassigning IPNs gives stocked parts the bags they sit in" do
    bag1, bag2 = @box_a.add_bags!(2)
    @org.update!(ipn_generation_mode: "incremental")
    in_bag = create_part(organization: @org)
    elsewhere = create_part(organization: @org)
    stock(in_bag, bag2, 4)
    stock(elsewhere, create_storage_location(organization: @org, location_type: "shelf"), 4)
    @org.update!(ipn_generation_mode: "box_bag")

    assert_equal 2, @org.reassign_ipns!(clear_unbagged: true)

    assert_equal bag2, in_bag.reload.bag
    assert_equal "A-2", in_bag.ipn
    assert_nil elsewhere.reload.ipn
    assert_includes @org.free_bags, bag1
  end

  test "reassigning IPNs moves a part out of a bag it left empty into the bag holding its stock" do
    reserved, = @box_a.add_bags!(1)
    elsewhere, = @box_b.add_bags!(1)
    part = create_part(organization: @org) # took A-1, received into B-1 instead
    stock(part, elsewhere, 10)
    stays = create_part(organization: @org, skip_bag_claim: true)
    stays_bag, = @box_b.add_bags!(1)
    stays.update!(bag: stays_bag)
    stock(stays, stays_bag, 3)

    assert_equal 1, @org.reassign_ipns!

    assert_equal [ elsewhere, "B-1" ], [ part.reload.bag, part.ipn ]
    assert_equal [ stays_bag, "B-2" ], [ stays.reload.bag, stays.ipn ]
    assert_equal reserved, @org.free_bags.first
  end

  test "reassigning IPNs keeps the reference of parts without a bag by default" do
    bag = @box_a.add_bags!(1).first
    @org.update!(ipn_generation_mode: "incremental")
    in_bag = create_part(organization: @org)
    elsewhere = create_part(organization: @org)
    old_ipn = elsewhere.ipn
    stock(in_bag, bag, 2)
    @org.update!(ipn_generation_mode: "box_bag")

    assert_equal 1, @org.reassign_ipns!

    assert_equal "A-1", in_bag.reload.ipn
    assert_equal old_ipn, elsewhere.reload.ipn
    assert_nil elsewhere.bag
  end

  test "reassigning IPNs clears a kept reference that a bag code takes over" do
    bag = @box_a.add_bags!(1).first
    @org.update!(ipn_generation_mode: "manual")
    squatter = create_part(organization: @org, ipn: "a-1")
    in_bag = create_part(organization: @org, ipn: "OLD")
    stock(in_bag, bag, 2)
    @org.update!(ipn_generation_mode: "box_bag")

    assert_equal 2, @org.reassign_ipns!

    assert_equal "A-1", in_bag.reload.ipn
    assert_nil squatter.reload.ipn
  end

  test "the reassignment plan shows the changes without writing them" do
    bag = @box_a.add_bags!(1).first
    @org.update!(ipn_generation_mode: "manual")
    holder = create_part(organization: @org, ipn: "A-1", bag: bag)
    in_bag = create_part(organization: @org, ipn: "OLD")
    stock(in_bag, @box_a.add_bags!(1).first, 2)
    untouched = create_part(organization: @org, ipn: "KEEP")
    @org.update!(ipn_generation_mode: "box_bag")

    entries = @org.ipn_reassignment_plan[:entries].index_by { |entry| entry[:part] }

    assert_not entries[holder][:changed]
    assert_equal [ "OLD", "A-2", true ], entries[in_bag].values_at(:from, :to, :changed)
    assert entries[in_bag][:takes_bag]
    assert_not entries[untouched][:changed]
    assert_equal [ "KEEP", nil ], @org.ipn_reassignment_plan(clear_unbagged: true)[:entries].find { |e| e[:part] == untouched }.values_at(:from, :to)
    assert_equal "OLD", in_bag.reload.ipn
    assert_nil in_bag.bag
  end

  test "ipn_preview lists the next free bags" do
    @box_a.add_bags!(3)

    assert_equal({ next: "A-1", examples: %w[A-2 A-3] }, @org.ipn_preview(example_count: 2))
  end
end
