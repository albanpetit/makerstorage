require "test_helper"

# Modular storage (numbered bags) through the parts, zones and settings controllers.
class BoxBagStorageControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = create_user
    @org = @user.organizations.first
    @org.update!(bags_enabled: true)
    @box = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    @category = create_category(organization: @org)
    sign_in @user
  end

  test "add_bags appends numbered bags to a box" do
    @box.add_bags!(2)

    assert_difference -> { @box.children.bags.count } => 3 do
      post add_bags_storage_location_path(@box), params: { count: 3 }
    end

    assert_redirected_to storage_locations_path(zone: @box.id)
    assert_equal %w[A-1 A-2 A-3 A-4 A-5], @box.children.bags.order(:position).pluck(:code)
    assert_includes flash[:notice], "A-3 to A-5"
  end

  test "add_bags refuses a zone that isn't a box, and silly counts" do
    shelf = create_storage_location(organization: @org, location_type: "shelf")

    assert_no_difference -> { StorageLocation.count } do
      post add_bags_storage_location_path(shelf), params: { count: 2 }
      post add_bags_storage_location_path(@box), params: { count: 0 }
      post add_bags_storage_location_path(@box), params: { count: 10_000 }
    end
  end

  test "add_bags can't reach another organization's box" do
    foreign_box = create_storage_location(organization: create_organization, location_type: "box", code: "A")

    post add_bags_storage_location_path(foreign_box), params: { count: 2 }

    assert_response :not_found
    assert_equal 0, foreign_box.children.count
  end

  test "add_bags is refused to a viewer" do
    viewer = create_user
    OrganizationMembership.create!(organization: @org, user: viewer, role: "viewer")
    sign_in viewer

    assert_no_difference -> { StorageLocation.count } do
      post add_bags_storage_location_path(@box), params: { count: 2 }
    end
  end

  test "create puts a new part and its opening stock in the first free bag" do
    bag = @box.add_bags!(1).first

    post parts_path, params: { part: { name: "Resistor 10k", category_id: @category.id }, initial_quantity: "12" }

    part = Part.find_by!(name: "Resistor 10k")
    assert_equal "MS-00001", part.ipn
    assert_equal bag, part.current_bag
    assert_equal 12, PartStorage.find_by!(part: part, storage_location: bag).quantity
  end

  test "create with opening stock on a shelf leaves the bags free" do
    bag = @box.add_bags!(1).first
    shelf = create_storage_location(organization: @org, name: "Shelf", location_type: "shelf")

    post parts_path, params: { part: { name: "Resistor 10k", category_id: @category.id }, initial_quantity: "12", initial_location_id: shelf.id }

    part = Part.find_by!(name: "Resistor 10k")
    assert_nil part.current_bag
    assert_equal "MS-00001", part.ipn
    assert_equal [ bag ], @org.free_bags.to_a
  end

  test "create with opening stock in a bag takes that bag" do
    _first, second = @box.add_bags!(2)

    post parts_path, params: { part: { name: "Resistor 10k", category_id: @category.id }, initial_quantity: "12", initial_location_id: second.id }

    part = Part.find_by!(name: "Resistor 10k")
    assert_equal second, part.current_bag
    assert_equal 12, PartStorage.find_by!(part: part, storage_location: second).quantity
  end

  test "import doesn't hand out bags to rows stocked elsewhere, and takes a bag the row names" do
    bag1, bag2 = @box.add_bags!(2)
    create_storage_location(organization: @org, name: "Shelf", location_type: "shelf")
    csv = <<~CSV
      Name,Category,Location,Quantity
      Resistor 10k,#{@category.name},Shelf,40
      Cap 100n,#{@category.name},A-2,10
      Diode,#{@category.name},,
    CSV

    perform_enqueued_jobs { post import_parts_path, params: { file: csv_upload(csv) } }

    assert_nil Part.find_by!(name: "Resistor 10k").current_bag
    assert_nil Part.find_by!(name: "Diode").current_bag
    cap = Part.find_by!(name: "Cap 100n")
    assert_equal bag2, cap.current_bag
    assert_equal 10, PartStorage.find_by!(part: cap, storage_location: bag2).quantity
    assert_equal [ bag1 ], @org.free_bags.to_a
  end

  test "import skips a row whose stock would land in another part's bag" do
    bag = @box.add_bags!(1).first
    holder = create_part(organization: @org, category: @category)
    csv = <<~CSV
      Name,Category,Location,Quantity
      Cap 100n,#{@category.name},A-1,10
    CSV

    perform_enqueued_jobs { post import_parts_path, params: { file: csv_upload(csv) } }

    assert_nil Part.find_by(name: "Cap 100n")
    assert_equal bag, holder.reload.current_bag
    assert_not PartStorage.where(storage_location: bag).where("quantity > 0").exists?
  end

  test "create takes the chosen bag and keeps a typed IPN" do
    _first, second = @box.add_bags!(2)

    post parts_path, params: { part: { name: "Cap 100n", category_id: @category.id, bag_id: second.id, ipn: "X-1" } }

    part = Part.find_by!(name: "Cap 100n")
    assert_equal [ second, "X-1" ], [ part.current_bag, part.ipn ]
  end

  test "update moves a part to another bag along with its stock" do
    bag1, bag2 = @box.add_bags!(2)
    part = create_part(organization: @org, category: @category)
    @org.stock_movements.create!(part: part, storage_location: bag1, movement_type: "in", quantity_delta: 7)

    patch part_path(part), params: { part: { bag_id: bag2.id } }

    assert_equal [ bag2, "MS-00001" ], [ part.reload.current_bag, part.ipn ]
    assert_equal 0, PartStorage.find_by!(part: part, storage_location: bag1).quantity
    assert_equal 7, PartStorage.find_by!(part: part, storage_location: bag2).quantity
    assert_equal [ false, true, true ], part.stock_movements.order(:id).map(&:transfer), "the bag change is a move, not a use"
  end

  test "storing a part in a scanned bag gathers its stock there and returns to the scanner" do
    bag = @box.add_bags!(1).first
    shelf = create_storage_location(organization: @org, name: "Shelf", location_type: "shelf", code: "S1")
    part = create_part(organization: @org, category: @category, ipn: nil)
    @org.stock_movements.create!(part: part, storage_location: shelf, movement_type: "in", quantity_delta: 9)

    patch part_path(part), params: { part: { bag_id: bag.id }, return_to: "scan", gather_stock: "1" }

    assert_redirected_to scan_path(code: "A-1")
    assert_equal bag, part.reload.current_bag
    assert_equal 0, PartStorage.find_by!(part: part, storage_location: shelf).quantity
    assert_equal 9, PartStorage.find_by!(part: part, storage_location: bag).quantity
    assert part.stock_movements.where.not(id: part.stock_movements.minimum(:id)).all?(&:transfer)
  end

  test "storing a part in a bag another part holds goes back to the scanner with the error" do
    bag = @box.add_bags!(1).first
    create_part(organization: @org, category: @category, bag: bag)
    part = create_part(organization: @org, category: @category)

    patch part_path(part), params: { part: { bag_id: bag.id }, return_to: "scan", gather_stock: "1" }, headers: { "HTTP_REFERER" => scan_url(code: "A-1") }

    assert_redirected_to scan_url(code: "A-1")
    assert_nil part.reload.current_bag
    assert flash[:alert].present?
  end

  test "the scanner flags a free bag, not one a part holds" do
    free, held = @box.add_bags!(2)
    create_part(organization: @org, category: @category, bag: held)

    get scan_path(code: free.code)
    assert inertia_props["result"]["location"]["free_bag"]

    get scan_path(code: held.code)
    assert_equal "location", inertia_props["result"]["kind"], "a bag's code opens the bag, whatever it holds"
    assert_not inertia_props["result"]["location"]["free_bag"]
  end

  test "the zones page names each bag's holder" do
    held, free = @box.add_bags!(2)
    create_part(organization: @org, category: @category, bag: held, name: "Resistor", value: "10K")

    get storage_locations_path

    rows = inertia_props["storage_locations"].index_by { |row| row["id"] }
    assert_equal "10K · Resistor", rows[held.id]["occupant"]
    assert_nil rows[free.id]["occupant"]
    assert_nil rows[@box.id]["occupant"]
  end

  test "the inventory search finds a part by the code of the bag it is in" do
    bag, = @box.add_bags!(2)
    part = create_part(organization: @org, category: @category, name: "Resistor")
    create_part(organization: @org, category: @category, name: "Capacitor")
    @org.stock_movements.create!(part: part, storage_location: bag, movement_type: "in", quantity_delta: 3)

    get parts_path(search: "A-1")

    assert_equal [ part.id ], inertia_props["matching_ids"]
  end

  test "the part detail shows the bag the part is in, until it's emptied" do
    bag = @box.add_bags!(1).first
    part = create_part(organization: @org, category: @category)

    bag_code = -> { get(edit_part_path(part, format: :json)) && response.parsed_body["part"]["bag_code"] }
    assert_equal "A-1", bag_code.call, "set aside for it"
    @org.stock_movements.create!(part: part, storage_location: bag, movement_type: "in", quantity_delta: 3)
    assert_equal "A-1", bag_code.call
    @org.stock_movements.create!(part: part, storage_location: bag, movement_type: "out", quantity_delta: -3)
    assert_nil bag_code.call
  end

  test "the add dialog takes a bag from the scanner's prefill" do
    get parts_path(new: 1, prefill: { bag_id: "42" })

    assert_equal({ "bag_id" => "42" }, inertia_props["add_prefill"])
  end

  test "update takes a part's stray stock out of another part's bag into the bag picked for it" do
    bag1, bag2 = @box.add_bags!(2)
    holder = create_part(organization: @org, category: @category)
    stray = create_part(organization: @org, category: @category, skip_bag_claim: true)
    @org.stock_movements.create!(part: holder, storage_location: bag1, movement_type: "in", quantity_delta: 5)
    # Two components in one bag, as before stock into another part's bag was refused.
    PartStorage.create!(part: stray, storage_location: bag1, quantity: 3)

    get edit_part_path(stray, format: :json)
    assert_equal [ bag2.id ], response.parsed_body["bag_options"].map { |bag| bag["id"] }

    patch part_path(stray), params: { part: { bag_id: bag2.id } }

    assert_equal bag2, stray.reload.current_bag
    assert_equal 0, PartStorage.find_by!(part: stray, storage_location: bag1).quantity
    assert_equal 3, PartStorage.find_by!(part: stray, storage_location: bag2).quantity
    assert_equal 5, PartStorage.find_by!(part: holder, storage_location: bag1).quantity
    assert_equal bag1, holder.reload.current_bag
  end

  test "the zones page drops emptied rows in bags" do
    bag1, bag2 = @box.add_bags!(2)
    holder = create_part(organization: @org, category: @category)
    stray = create_part(organization: @org, category: @category, skip_bag_claim: true)
    @org.stock_movements.create!(part: holder, storage_location: bag1, movement_type: "in", quantity_delta: 5)
    PartStorage.create!(part: stray, storage_location: bag1, quantity: 0)
    PartStorage.create!(part: stray, storage_location: bag2, quantity: 0)

    get storage_locations_path(stock_zone: bag1.id)
    assert_equal [ holder.id ], inertia_props["zone_stock"]["entries"].map { |row| row["part"]["id"] }
    counts = inertia_props["storage_locations"].to_h { |zone| [ zone["id"], zone["refs"] ] }
    assert_equal [ 1, 0 ], [ counts[bag1.id], counts[bag2.id] ]

    get storage_locations_path(stock_zone: bag2.id)
    assert_empty inertia_props["zone_stock"]["entries"]
  end

  test "the part detail lists the part's own bag first" do
    bag1, bag2 = @box.add_bags!(2)
    holder = create_part(organization: @org, category: @category)
    stray = create_part(organization: @org, category: @category, skip_bag_claim: true)
    @org.stock_movements.create!(part: holder, storage_location: bag1, movement_type: "in", quantity_delta: 5)
    PartStorage.create!(part: stray, storage_location: bag1, quantity: 0)
    stray.update!(bag: bag2)
    @org.stock_movements.create!(part: stray, storage_location: bag2, movement_type: "in", quantity_delta: 3)

    get part_path(stray, format: :json)

    assert_equal [ bag2.id ], response.parsed_body["storages"].map { |storage| storage["location_id"] }
  end

  test "a bag the part was moved out of isn't listed in its detail or the inventory" do
    bag1, bag2 = @box.add_bags!(2)
    part = create_part(organization: @org, category: @category, name: "DMN3009") # takes A-1
    @org.stock_movements.create!(part: part, storage_location: bag1, movement_type: "in", quantity_delta: 16)
    @org.stock_movements.create!(part: part, storage_location: bag1, movement_type: "out", quantity_delta: -16, transfer: true)
    @org.stock_movements.create!(part: part, storage_location: bag2, movement_type: "in", quantity_delta: 16, transfer: true)

    get part_path(part, format: :json)
    assert_equal [ [ bag2.id, 16 ] ], response.parsed_body["storages"].map { |storage| [ storage["location_id"], storage["quantity"] ] }

    get parts_path
    assert_equal [ "Bag A-2" ], inertia_props["parts"].find { |row| row["id"] == part.id }["location_names"]

    get parts_path(search: "A-1")
    assert_not_includes inertia_props["parts"].map { |row| row["id"] }, part.id
  end

  test "a part can take the bag only its own stock sits in" do
    bag1, = @box.add_bags!(1)
    part = create_part(organization: @org, category: @category, skip_bag_claim: true)
    @org.stock_movements.create!(part: part, storage_location: bag1, movement_type: "in", quantity_delta: 4)

    get edit_part_path(part, format: :json)
    assert_equal [ bag1.id ], response.parsed_body["bag_options"].map { |bag| bag["id"] }

    patch part_path(part), params: { part: { bag_id: bag1.id } }

    assert_equal bag1, part.reload.current_bag
    assert_equal 4, PartStorage.find_by!(part: part, storage_location: bag1).quantity
  end

  test "update refuses a bag another part holds" do
    bag1, bag2 = @box.add_bags!(2)
    part = create_part(organization: @org, category: @category)
    create_part(organization: @org, category: @category)

    patch part_path(part), params: { part: { bag_id: bag2.id } }

    assert_equal bag1, part.reload.current_bag
  end

  test "bag_id is ignored without modular storage" do
    bag = @box.add_bags!(1).first
    @org.update!(bags_enabled: false)

    post parts_path, params: { part: { name: "Diode", category_id: @category.id, bag_id: bag.id } }

    assert_nil Part.find_by!(name: "Diode").current_bag
  end

  test "the parts list and detail offer the free bags plus the part's own" do
    bag1, bag2 = @box.add_bags!(2)
    part = create_part(organization: @org, category: @category)

    get parts_path
    assert_equal [ { "id" => bag2.id, "code" => "A-2" } ], inertia_props["bag_options"]

    get edit_part_path(part, format: :json)
    assert_equal [ bag1.id, bag2.id ], response.parsed_body["bag_options"].map { |bag| bag["id"] }
    assert_equal bag1.id, response.parsed_body["part"]["bag_id"]
  end

  test "the part form offers a new bag in each coded box, with its code" do
    @box.add_bags!(2)
    box_b = create_storage_location(organization: @org, name: "Box B", location_type: "box", code: "B")
    create_storage_location(organization: @org, name: "Uncoded box", location_type: "box")
    create_storage_location(organization: create_organization, name: "Foreign box", location_type: "box", code: "C")
    part = create_part(organization: @org, category: @category)

    get parts_path
    assert_equal [
      { "id" => @box.id, "name" => "Box A", "next_code" => "A-3" },
      { "id" => box_b.id, "name" => "Box B", "next_code" => "B-1" }
    ], inertia_props["bag_boxes"]

    get edit_part_path(part, format: :json)
    assert_equal [ @box.id, box_b.id ], response.parsed_body["bag_boxes"].map { |box| box["id"] }
  end

  test "create opens a new bag in the chosen box and puts the part and its stock in it" do
    @box.add_bags!(1)

    assert_difference -> { @box.children.bags.count } => 1 do
      post parts_path, params: { part: { name: "Cap 100n", category_id: @category.id, new_bag_box_id: @box.id }, initial_quantity: "5" }
    end

    part = Part.find_by!(name: "Cap 100n")
    assert_equal "A-2", part.current_bag.code
    assert_equal @box, part.current_bag.parent
    assert_equal 5, PartStorage.find_by!(part: part, storage_location: part.current_bag).quantity
  end

  test "a refused new part leaves no new bag behind" do
    assert_no_difference -> { StorageLocation.count } do
      post parts_path, params: { part: { name: "", category_id: @category.id, new_bag_box_id: @box.id } }
    end
    assert_nil Part.find_by(category: @category)
  end

  test "create refuses a new bag in a box of another organization or in an uncoded box" do
    foreign_box = create_storage_location(organization: create_organization, location_type: "box", code: "Z")
    uncoded_box = create_storage_location(organization: @org, name: "Uncoded", location_type: "box")

    assert_no_difference [ "Part.count", "StorageLocation.count" ] do
      post parts_path, params: { part: { name: "Cap 100n", category_id: @category.id, new_bag_box_id: foreign_box.id } }
      post parts_path, params: { part: { name: "Cap 100n", category_id: @category.id, new_bag_box_id: uncoded_box.id } }
    end
  end

  test "update moves a part into a new bag along with its stock" do
    bag = @box.add_bags!(1).first
    part = create_part(organization: @org, category: @category)
    @org.stock_movements.create!(part: part, storage_location: bag, movement_type: "in", quantity_delta: 4)

    patch part_path(part), params: { part: { bag_id: "", new_bag_box_id: @box.id } }

    part.reload
    assert_equal "A-2", part.current_bag.code
    assert_equal 0, PartStorage.find_by!(part: part, storage_location: bag).quantity
    assert_equal 4, PartStorage.find_by!(part: part, storage_location: part.current_bag).quantity
  end

  test "new_bag_box_id is ignored without modular storage" do
    @org.update!(bags_enabled: false)

    assert_no_difference -> { StorageLocation.count } do
      post parts_path, params: { part: { name: "Diode", category_id: @category.id, new_bag_box_id: @box.id } }
    end
    assert_nil Part.find_by!(name: "Diode").current_bag
  end

  test "renaming a box onto another zone's code is an error, not a crash" do
    @box.add_bags!(1)
    create_storage_location(organization: @org, name: "Drawer", location_type: "drawer", code: "B-1")

    patch storage_location_path(@box), params: { storage_location: { name: @box.name, location_type: "box", code: "B" } }

    assert_redirected_to storage_locations_path
    assert_match(/B-1/, flash[:alert])
    assert_equal "A", @box.reload.code
  end

  test "settings save modular storage and its separator, which recodes the bags" do
    @org.update!(bags_enabled: false)
    bag = @box.add_bags!(1).first

    patch settings_path, params: { organization: { bags_enabled: "1", bag_separator: "." } }

    assert_redirected_to settings_path
    assert_equal [ true, "." ], [ @org.reload.bags_enabled, @org.bag_separator ]
    assert_equal "A.1", bag.reload.code
  end

  test "changing the bag separator onto a zone code in use is an error, not a crash" do
    @box.add_bags!(1)
    create_storage_location(organization: @org, name: "Drawer", location_type: "drawer", code: "A.1")

    patch settings_path, params: { organization: { bag_separator: "." } }

    assert_redirected_to settings_path
    assert_equal "-", @org.reload.bag_separator
  end

  test "settings show the free bags" do
    @box.add_bags!(2)

    get settings_path

    organization = inertia_props["organization"]
    assert_equal 2, organization["free_bags_count"]
    assert_equal %w[A-1 A-2], organization["free_bag_codes"]
  end

  test "reassign_ipns renumbers parts in bags like any other" do
    bag = @box.add_bags!(1).first
    @org.update!(ipn_generation_mode: "manual")
    part = create_part(organization: @org, category: @category, ipn: "A-1")
    @org.stock_movements.create!(part: part, storage_location: bag, movement_type: "in", quantity_delta: 3)
    @org.update!(ipn_generation_mode: "incremental")

    get reassign_ipns_preview_settings_path, as: :json
    assert_equal [ { "id" => part.id, "name" => part.name, "from" => "A-1", "to" => "MS-00001" } ], response.parsed_body["changes"]

    post reassign_ipns_settings_path

    assert_equal [ "MS-00001", bag ], [ part.reload.ipn, part.current_bag ]
  end

  private

  def inertia_props
    JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])["props"]
  end

  def csv_upload(content)
    file = Tempfile.new([ "import", ".csv" ], binmode: true)
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, "text/csv")
  end
end
