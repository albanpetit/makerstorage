require "test_helper"

class PartsControllerTest < ActionDispatch::IntegrationTest
  test "redirects a signed-out visitor to login" do
    get parts_path
    assert_redirected_to new_user_session_path
  end

  test "renders parts with the fields the inventory table needs" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors", color: "#F4A52B")
    location = create_storage_location(organization: org, name: "Shelf A")
    supplier = create_supplier(organization: org, name: "Mouser")
    part = create_part(organization: org, category: category, package_type: "0603", unit_price: 0.05)
    PartStorage.create!(part: part, storage_location: location, quantity: 25)
    PartSupplier.create!(part: part, supplier: supplier, is_preferred: true, unit_price: 0.04)

    sign_in user
    get parts_path
    assert_response :success

    part_json = inertia_props["parts"].find { |p| p["id"] == part.id }
    assert_equal "0603", part_json["package_type"]
    assert_equal 25, part_json["total_quantity"]
    assert_equal [ "Shelf A" ], part_json["location_names"]
    assert_equal "Mouser", part_json["supplier_name"]
    assert_equal category.id, part_json["category"]["id"]
    assert_equal "#F4A52B", part_json["category"]["color"]
  end

  test "serializes a thumbnail_url for parts with an attached image" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    with_image = create_part(organization: org, category: category, name: "With image")
    without_image = create_part(organization: org, category: category, name: "No image")
    non_image = create_part(organization: org, category: category, name: "Non-image attachment")
    hotlinked = create_part(
      organization: org, category: category, name: "Hotlinked",
      image_source_url: "https://www.mouser.com/img.png"
    )
    with_image.images.attach(
      io: StringIO.new("fake-image-bytes"), filename: "part.png", content_type: "image/png"
    )
    # A non-image attachment (e.g. an HTML error page a supplier returned in
    # place of an image) must not surface as a thumbnail.
    non_image.images.attach(
      io: StringIO.new("<html>not an image</html>"), filename: "oops.html", content_type: "text/html"
    )

    sign_in user
    get parts_path
    assert_response :success

    with_json = inertia_props["parts"].find { |p| p["id"] == with_image.id }
    without_json = inertia_props["parts"].find { |p| p["id"] == without_image.id }
    non_image_json = inertia_props["parts"].find { |p| p["id"] == non_image.id }
    hotlinked_json = inertia_props["parts"].find { |p| p["id"] == hotlinked.id }
    assert with_json["thumbnail_url"].present?, "expected a thumbnail URL for a part with an image"
    assert_nil without_json["thumbnail_url"]
    assert_nil non_image_json["thumbnail_url"]
    # No uploaded image: fall back to the hotlinked supplier URL.
    assert_equal "https://www.mouser.com/img.png", hotlinked_json["thumbnail_url"]

    # The URL must serve the image without an image processor (no variant): the
    # member-only file route serves the original bytes.
    get with_json["thumbnail_url"]
    assert_response :success
    assert_equal "fake-image-bytes", response.body
  end

  test "serializes decimal fields as JSON numbers, not strings" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    supplier = create_supplier(organization: org)
    part = create_part(organization: org, category: category, unit_price: 12.5)
    PartSupplier.create!(part: part, supplier: supplier, unit_price: 9.99)

    sign_in user
    get part_path(part), headers: { "Accept" => "application/json" }
    assert_response :success

    part_json = JSON.parse(response.body)["part"]
    assert_kind_of Numeric, part_json["unit_price"]
    assert_equal 12.5, part_json["unit_price"]
    assert_kind_of Numeric, part_json["part_suppliers"].first["unit_price"]
    assert_equal 9.99, part_json["part_suppliers"].first["unit_price"]
  end

  test "show provides storages with location paths, movements, and location options" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    room = create_storage_location(organization: org, name: "Workshop", location_type: "room")
    shelf = create_storage_location(organization: org, name: "Shelf B2", location_type: "shelf", parent: room)
    part = create_part(organization: org, category: category)
    PartStorage.create!(part: part, storage_location: shelf, quantity: 40)
    StockMovement.create!(
      organization: org, part: part, storage_location: shelf, user: user,
      movement_type: "out", quantity_delta: -5, reason: "Project X"
    )

    sign_in user
    get part_path(part), headers: { "Accept" => "application/json" }
    assert_response :success
    props = JSON.parse(response.body)

    storage = props["storages"].first
    assert_equal [ "Workshop", "Shelf B2" ], storage["location_path"]
    assert_equal 35, storage["quantity"]

    movement = props["movements"].first
    assert_equal "out", movement["movement_type"]
    assert_equal(-5, movement["quantity_delta"])
    assert_equal "Project X", movement["reason"]
    assert_equal "Shelf B2", movement["location_name"]

    assert props["storage_locations"].any? { |l| l["name"].include?("Shelf B2") }
  end

  test "show lists the projects reserving the part, oldest reservation first" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org, category: create_category(organization: org))
    later = create_project(organization: org, name: "Later kit", status: "confirmed", reserved_at: 1.hour.ago)
    later.project_lines.create!(part: part, quantity: 2, match_type: "manual")
    first = create_project(organization: org, name: "First kit", reference: "PRJ-1", status: "confirmed", reserved_at: 2.hours.ago)
    first.project_lines.create!(part: part, quantity: 3, match_type: "manual")
    first.project_lines.create!(part: part, quantity: 1, match_type: "manual")
    create_project(organization: org, name: "Draft kit").project_lines.create!(part: part, quantity: 9, match_type: "manual")

    sign_in user
    get part_path(part), headers: { "Accept" => "application/json" }
    reservations = JSON.parse(response.body)["reservations"]

    assert_equal [ [ "First kit", "PRJ-1", 4 ], [ "Later kit", nil, 2 ] ],
                 reservations.map { |r| [ r["name"], r["reference"], r["quantity"] ] }

    org.update!(stock_reservations_enabled: false)
    get part_path(part), headers: { "Accept" => "application/json" }
    assert_empty JSON.parse(response.body)["reservations"]
  end

  test "show redirects a direct HTML visit to the inventory list" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org, category: create_category(organization: org))

    sign_in user
    get part_path(part)
    assert_redirected_to parts_path
  end

  test "show responds with the part detail as JSON for the detail sidebar" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    shelf = create_storage_location(organization: org, name: "Shelf B2", location_type: "shelf")
    part = create_part(organization: org, category: category)
    PartStorage.create!(part: part, storage_location: shelf, quantity: 40)

    sign_in user
    get part_path(part), headers: { "Accept" => "application/json" }
    assert_response :success
    assert_equal "application/json", response.media_type

    body = JSON.parse(response.body)
    assert_equal part.id, body["part"]["id"]
    assert_equal 40, body["storages"].first["quantity"]
    assert body.key?("movements")
    assert body.key?("storage_locations")
  end

  test "destroy deletes a part without movements" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)

    sign_in user
    assert_difference -> { Part.count } => -1 do
      delete part_path(part)
    end
    assert_redirected_to parts_path
  end

  test "destroy with_history deletes a part with movements for an admin" do
    user = create_user
    org = user.organizations.first
    location = create_storage_location(organization: org)
    part = create_part(organization: org)
    StockMovement.create!(organization: org, part: part, storage_location: location, user: user, movement_type: "in", quantity_delta: 1)

    sign_in user
    get part_path(part, format: :json)
    assert_equal 1, JSON.parse(response.body)["history"]["movements"]

    assert_difference -> { Part.count } => -1, -> { StockMovement.count } => -1 do
      delete part_path(part), params: { with_history: 1 }
    end
    assert_redirected_to parts_path
    assert_equal I18n.t("flash.parts.part_deleted_with_history"), flash[:notice]
  end

  test "destroy with with_history=0 is a plain delete" do
    user = create_user
    org = user.organizations.first
    location = create_storage_location(organization: org)
    part = create_part(organization: org)
    StockMovement.create!(organization: org, part: part, storage_location: location, user: user, movement_type: "in", quantity_delta: 1)

    sign_in user
    assert_no_difference -> { Part.count } do
      delete part_path(part), params: { with_history: "0" }
    end
  end

  test "destroy with_history is admin-only" do
    owner = create_user
    org = owner.organizations.first
    member = create_user
    OrganizationMembership.create!(organization: org, user: member, role: "member")
    location = create_storage_location(organization: org)
    part = create_part(organization: org)
    StockMovement.create!(organization: org, part: part, storage_location: location, user: owner, movement_type: "in", quantity_delta: 1)

    sign_in member
    assert_no_difference -> { Part.count } do
      delete part_path(part), params: { with_history: 1 }
    end
    assert_equal I18n.t("flash.application.you_don_t_have_admin_access"), flash[:alert]
  end

  test "destroy refuses a part with recorded movements and reports the error" do
    user = create_user
    org = user.organizations.first
    location = create_storage_location(organization: org)
    part = create_part(organization: org)
    StockMovement.create!(
      organization: org, part: part, storage_location: location, user: user,
      movement_type: "in", quantity_delta: 10
    )

    sign_in user
    assert_no_difference "Part.count" do
      delete part_path(part)
    end
    assert_redirected_to parts_path
    follow_redirect!
    assert flash[:alert].present?
  end

  test "index echoes the list filters it applied" do
    user = create_user
    sign_in user

    get parts_path(search: "resistor", status: [ "low", "bogus" ], sort: "qtyAsc")
    assert_response :success
    filters = inertia_props["filters"]
    assert_equal "resistor", filters["search"]
    assert_equal [ "low" ], filters["status"]
    assert_equal "qtyAsc", filters["sort"]
  end

  test "index sends one page of parts plus the ids and counts for every match" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    ids = Array.new(PartsIndexQuery::PAGE_SIZE + 2) { |i| create_part(organization: org, category: category, name: format("R%03d", i)).id }
    other = create_organization
    create_part(organization: other, name: "Foreign part")

    sign_in user
    get parts_path(page: 2)
    assert_response :success

    props = inertia_props
    assert_equal ids.last(2), props["parts"].map { |p| p["id"] }
    assert_equal ids, props["matching_ids"]
    assert_equal ids.size, props["total_count"]
    assert_equal({ "page" => 2, "page_count" => 2, "page_size" => PartsIndexQuery::PAGE_SIZE, "total" => ids.size }, props["pagination"])
    assert_equal [ { "id" => category.id, "name" => "Resistors", "count" => ids.size } ], props["facets"]["categories"]
    assert_nil props["part_identifiers"], "import identifiers are only sent on request"
  end

  test "index filters the parts it sends" do
    user = create_user
    org = user.organizations.first
    match = create_part(organization: org, name: "Ceramic cap", package_type: "0603")
    create_part(organization: org, name: "Ceramic cap big", package_type: "1206")

    sign_in user
    get parts_path(search: "ceramic", package: [ "0603" ])

    assert_equal [ match.id ], inertia_props["parts"].map { |p| p["id"] }
    assert_equal [ match.id ], inertia_props["matching_ids"]
  end

  test "rows returns full list rows for the given ids, scoped to the organization" do
    user = create_user
    org = user.organizations.first
    mine = create_part(organization: org, name: "Mine", mpn: "M-1")
    foreign = create_part(organization: create_organization, name: "Foreign")

    sign_in user
    post rows_parts_path, params: { part_ids: [ mine.id, foreign.id ] }, as: :json
    assert_response :success

    parts = response.parsed_body["parts"]
    assert_equal [ mine.id ], parts.map { |p| p["id"] }
    assert_equal "M-1", parts.first["mpn"]
  end

  test "rows returns every part matching the list filters" do
    user = create_user
    org = user.organizations.first
    a = create_part(organization: org, name: "Alpha widget")
    b = create_part(organization: org, name: "Beta widget")
    create_part(organization: org, name: "Gamma")

    sign_in user
    post rows_parts_path, params: { filters: { search: "widget" } }, as: :json

    assert_equal [ a.id, b.id ], response.parsed_body["parts"].map { |p| p["id"] }
  end

  test "a bulk action returns to the filtered list it was started from" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    category = create_category(organization: org)

    sign_in user
    list = parts_path(search: "part", page: 2)
    post bulk_update_category_parts_path, params: { part_ids: [ part.id ], category_id: category.id },
      headers: { "HTTP_REFERER" => "http://www.example.com#{list}" }

    assert_redirected_to "http://www.example.com#{list}"
  end

  test "index provides categories and storage_locations for the add-part modal" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Shelf A")

    sign_in user
    get parts_path
    assert_response :success

    props = inertia_props
    assert_includes props["categories"].map { |c| c["id"] }, category.id
    assert_includes props["storage_locations"].map { |l| l["id"] }, location.id
  end

  test "index lists storage zones as a tree sorted by full path" do
    user = create_user
    org = user.organizations.first
    lab = create_storage_location(organization: org, name: "Lab", location_type: "room")
    box = create_storage_location(organization: org, name: "Box 3", location_type: "box", parent: lab, code: "B3")
    attic = create_storage_location(organization: org, name: "attic", location_type: "room")

    sign_in user
    get parts_path

    locations = inertia_props["storage_locations"]
    assert_equal [ attic.id, lab.id, box.id ], locations.map { |l| l["id"] }
    assert_equal(
      { "id" => box.id, "name" => "Lab > Box 3", "short_name" => "Box 3", "parent_id" => lab.id,
        "location_type" => "box", "code" => "B3" },
      locations.find { |l| l["id"] == box.id }
    )
  end

  test "index lists categories as a tree sorted by full path" do
    user = create_user
    org = user.organizations.first
    passives = create_category(organization: org, name: "Passives", code: "PAS")
    smd = create_category(organization: org, name: "SMD", parent: passives)
    actives = create_category(organization: org, name: "actives")
    zener = create_category(organization: org, name: "Zener", parent: actives)

    sign_in user
    get parts_path

    categories = inertia_props["categories"]
    assert_equal [ actives.id, zener.id, passives.id, smd.id ], categories.map { |c| c["id"] }
    smd_json = categories.find { |c| c["id"] == smd.id }
    assert_equal "Passives > SMD", smd_json["name"]
    assert_equal "SMD", smd_json["short_name"]
    assert_equal passives.id, smd_json["parent_id"]
    assert_equal 1, smd_json["depth"]
    assert_equal "PAS", categories.find { |c| c["id"] == passives.id }["code"]
  end

  test "index provides footprints, suppliers, and tags for the add-part modal" do
    user = create_user
    org = user.organizations.first
    footprint = create_footprint(organization: org, name: "0603")
    supplier = create_supplier(organization: org, name: "Mouser")
    tag = create_tag(organization: org, name: "smd")

    sign_in user
    get parts_path
    assert_response :success

    props = inertia_props
    assert_includes props["footprints"].map { |f| f["id"] }, footprint.id
    assert_includes props["suppliers"].map { |s| s["id"] }, supplier.id
    assert_includes props["tags"].map { |t| t["id"] }, tag.id
  end

  test "index opens the add-part modal when the new param is present" do
    user = create_user

    sign_in user
    get parts_path(new: 1)
    assert_response :success
    assert_equal true, inertia_props["open_add"]

    get parts_path
    assert_equal false, inertia_props["open_add"]
  end

  test "index prefills the add-part modal from a scanned supplier label" do
    user = create_user

    sign_in user
    get parts_path(new: 1, prefill: { mpn: " NE555P ", provider: "digikey", supplier_sku: "296-1395-5-ND", quantity: "25", manufacturer: "", lot: "x" })
    assert_equal({ "mpn" => "NE555P", "provider" => "digikey", "supplier_sku" => "296-1395-5-ND", "quantity" => "25" }, inertia_props["add_prefill"])

    get parts_path(prefill: { mpn: "NE555P" })
    assert_nil inertia_props["add_prefill"]
  end

  test "create returns to the scanner on the new part when asked to" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    location = create_storage_location(organization: org)

    sign_in user
    post parts_path, params: {
      part: { name: "NE555P", mpn: "NE555P", category_id: category.id },
      initial_location_id: location.id, initial_quantity: 25, return_to: "scan"
    }

    part = Part.find_by!(mpn: "NE555P")
    assert_redirected_to scan_path(code: "part:#{part.id}")
    assert_equal 25, part.total_quantity

    post parts_path, params: { part: { name: "Other", category_id: category.id }, return_to: "https://evil.example" }
    assert_redirected_to parts_path
  end

  test "create builds a part from the quick-add modal" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")

    sign_in user
    assert_difference -> { Part.count } => 1 do
      post parts_path, params: { part: { name: "Resistor 10k", category_id: category.id } }
    end

    assert_redirected_to parts_path
    part = Part.find_by(name: "Resistor 10k")
    assert_equal category, part.category
  end

  test "create persists a manually entered ipn in manual mode" do
    user = create_user
    org = user.organizations.first
    org.update!(ipn_generation_mode: "manual")
    category = create_category(organization: org, name: "Resistors")

    sign_in user
    post parts_path, params: { part: { name: "Resistor 10k", category_id: category.id, ipn: "MS-0042" } }

    assert_equal "MS-0042", Part.find_by(name: "Resistor 10k").ipn
  end

  test "create attaches the tags named by tag_ids" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    tag_a = create_tag(organization: org, name: "RoHS")
    tag_b = create_tag(organization: org, name: "favorite")

    sign_in user
    post parts_path, params: { part: { name: "Resistor 10k", category_id: category.id, tag_ids: [ tag_a.id, tag_b.id ] } }

    part = Part.find_by(name: "Resistor 10k")
    assert_equal [ tag_a, tag_b ].sort, part.tags.sort
  end

  test "update sets the part's KiCad symbol and footprint overrides" do
    user = create_user
    part = create_part(organization: user.organizations.first)

    sign_in user
    patch part_path(part), params: { part: { name: part.name, category_id: part.category_id,
      kicad_symbol: "Device:R_Small", kicad_footprint: "Resistor_SMD:R_0402_1005Metric" } }

    part.reload
    assert_equal "Device:R_Small", part.kicad_symbol
    assert_equal "Resistor_SMD:R_0402_1005Metric", part.kicad_footprint
  end

  test "update replaces the set of attached tags" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    old_tag = create_tag(organization: org, name: "old")
    new_tag = create_tag(organization: org, name: "new")
    part.tags << old_tag

    sign_in user
    patch part_path(part), params: { part: { name: part.name, category_id: part.category_id, tag_ids: [ new_tag.id ] } }

    assert_equal [ new_tag ], part.reload.tags
  end

  test "update clears tags when tag_ids is empty" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    part.tags << create_tag(organization: org)

    sign_in user
    patch part_path(part), params: { part: { name: part.name, category_id: part.category_id, tag_ids: [] } }

    assert_empty part.reload.tags
  end

  test "edit responds with the full part as JSON for the edit modal" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    supplier = create_supplier(organization: org, name: "Mouser")
    part = create_part(organization: org, category: category, mpn: "RES-10K", description: "10k resistor")
    PartSupplier.create!(part: part, supplier: supplier, supplier_sku: "M-1", unit_price: 0.04)

    sign_in user
    get edit_part_path(part), headers: { "Accept" => "application/json" }
    assert_response :success

    body = JSON.parse(response.body)["part"]
    assert_equal part.id, body["id"]
    assert_equal "RES-10K", body["mpn"]
    assert_equal "10k resistor", body["description"]
    assert_equal category.id, body["category_id"]
    assert_equal "M-1", body["part_suppliers"].first["supplier_sku"]
  end

  test "edit denies JSON access to a part from another organization" do
    user = create_user
    foreign_part = create_part(organization: create_organization)

    sign_in user
    get edit_part_path(foreign_part), headers: { "Accept" => "application/json" }
    assert_response :not_found
  end

  test "update links a new supplier via nested attributes" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    supplier = create_supplier(organization: org, name: "Mouser")

    sign_in user
    assert_difference -> { part.part_suppliers.count }, 1 do
      patch part_path(part), params: { part: {
        name: part.name, category_id: part.category_id,
        part_suppliers_attributes: [ { supplier_id: supplier.id, supplier_sku: "M-1", is_preferred: true } ]
      } }
    end

    link = part.part_suppliers.reload.first
    assert_equal supplier.id, link.supplier_id
    assert_equal "M-1", link.supplier_sku
    assert link.is_preferred
  end

  test "update removes a supplier via _destroy" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    supplier = create_supplier(organization: org)
    link = PartSupplier.create!(part: part, supplier: supplier)

    sign_in user
    assert_difference -> { part.part_suppliers.count }, -1 do
      patch part_path(part), params: { part: {
        name: part.name, category_id: part.category_id,
        part_suppliers_attributes: [ { id: link.id, _destroy: true } ]
      } }
    end
  end

  test "update returns to the referring page so the edit modal flow stays put" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)

    sign_in user
    patch part_path(part),
      params: { part: { name: "Renamed", category_id: part.category_id } },
      headers: { "Referer" => parts_url }

    assert_redirected_to parts_url
    assert_equal "Renamed", part.reload.name
  end

  test "create never links a tag from another organization" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    foreign_tag = create_tag(organization: create_organization, name: "foreign")

    sign_in user
    post parts_path, params: { part: { name: "Resistor 10k", category_id: category.id, tag_ids: [ foreign_tag.id ] } }

    part = org.parts.find_by!(name: "Resistor 10k")
    assert_empty part.tags
    assert_not PartTag.exists?(tag: foreign_tag)
  end

  test "edit serializes the tag options and the part's current tag_ids" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    tag = create_tag(organization: org, name: "RoHS")
    part.tags << tag

    sign_in user
    get edit_part_path(part)
    assert_response :success

    assert_includes inertia_props["part"]["tag_ids"], tag.id
    assert_includes inertia_props["tags"].map { |t| t["name"] }, "RoHS"
  end

  test "create assigns initial stock via a stock movement when a location and quantity are given" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Shelf A")

    sign_in user
    assert_difference -> { StockMovement.count } => 1 do
      post parts_path, params: {
        part: { name: "Resistor 10k", category_id: category.id },
        initial_location_id: location.id,
        initial_quantity: "25"
      }
    end

    part = Part.find_by(name: "Resistor 10k")
    assert_equal 25, part.total_quantity
    movement = StockMovement.last
    assert_equal "in", movement.movement_type
    assert_equal location, movement.storage_location
  end

  test "create saves nothing when the initial stock can't be recorded" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Shelf A")

    sign_in user
    assert_no_difference [ "Part.count", "StockMovement.count" ] do
      post parts_path, params: {
        part: { name: "Resistor 10k", category_id: category.id },
        initial_location_id: location.id,
        initial_quantity: "3000000000"
      }, headers: { "HTTP_REFERER" => parts_url }
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/too large/i, Array(inertia_props["errors"]["initial_quantity"]).join)
  end

  test "create does not assign stock when no location is given" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")

    sign_in user
    assert_no_difference "StockMovement.count" do
      post parts_path, params: { part: { name: "Resistor 10k", category_id: category.id }, initial_quantity: "25" }
    end
  end

  test "create redirects back to the referring page on validation failure" do
    user = create_user

    sign_in user
    post parts_path, params: { part: { name: "", category_id: "" } }, headers: { "HTTP_REFERER" => parts_url }

    assert_redirected_to parts_path
  end

  test "import creates new parts and auto-creates missing categories" do
    user = create_user
    sign_in user

    csv = <<~CSV
      Name,Category,MPN,Value,Unit Price
      Resistor 10k,Resistors,RES-10K,10kOhm,0.05
    CSV

    assert_difference -> { Part.count } => 1, -> { Category.count } => 1 do
      import_csv(csv)
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/1 created, 0 updated, 0 skipped/, last_import_message)

    part = Part.find_by(mpn: "RES-10K")
    assert_equal "Resistor 10k", part.name
    assert_equal "Resistors", part.category.name
  end

  test "import updates an existing part matched by mpn" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    create_part(organization: org, category: category, name: "Old name", mpn: "RES-10K")

    csv = <<~CSV
      Name,Category,MPN,Value
      Resistor 10k,Resistors,RES-10K,10kOhm
    CSV

    sign_in user
    assert_no_difference "Part.count" do
      import_csv(csv)
    end

    assert_match(/0 created, 1 updated, 0 skipped/, last_import_message)
    assert_equal "Resistor 10k", Part.find_by(mpn: "RES-10K").name
  end

  test "import matches an existing part's mpn regardless of case" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    part = create_part(organization: org, category: category, name: "Old name", mpn: "RES-10K")

    csv = <<~CSV
      Name,Category,MPN
      Resistor 10k,Resistors,res-10k
    CSV

    sign_in user
    assert_no_difference "Part.count" do
      import_csv(csv)
    end

    assert_match(/0 created, 1 updated, 0 skipped/, last_import_message)
    assert_equal "Resistor 10k", part.reload.name
  end

  test "import skips rows missing a name or category" do
    user = create_user
    sign_in user

    csv = <<~CSV
      Name,Category,MPN
      ,Resistors,RES-1
      Resistor 4.7k,,RES-2
    CSV

    assert_no_difference "Part.count" do
      import_csv(csv)
    end

    assert_match(/0 created, 0 updated, 2 skipped/, last_import_message)
  end

  test "import recognizes French BOM-style column synonyms" do
    user = create_user
    sign_in user

    csv = <<~CSV
      Reference;Designation;Categorie;Valeur;Boitier;Emplacement;Fournisseur;Quantite;Seuil;PU_EUR
      RES-10K;Resistor 10k;Resistors;10kOhm;0603;Shelf A;Mouser;150;50;0,05
    CSV

    assert_difference -> { Part.count } => 1, -> { StorageLocation.count } => 1 do
      import_csv(csv)
    end

    part = Part.find_by(sku: "RES-10K")
    assert_equal "Resistor 10k", part.name
    assert_equal "0603", part.package_type
    assert_equal 50, part.min_stock_threshold
    assert_equal 150, part.total_quantity
    assert_equal [ "Shelf A" ], part.storage_locations.map(&:name)
    assert_equal 0.05, part.unit_price.to_f
  end

  test "import skips a row the ledger refuses without leaving a half-imported part" do
    user = create_user
    org = user.organizations.first

    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      Good part,Resistors,GOOD-1,Shelf,10
      Bad stock,Resistors,BAD-1,Shelf,-5
    CSV

    sign_in user
    import_csv(csv)

    assert_redirected_to parts_path
    assert_match(/1 created, 0 updated, 1 skipped/, last_import_message)
    assert org.parts.exists?(mpn: "GOOD-1")
    assert_not org.parts.exists?(mpn: "BAD-1"), "the part of a refused row must be rolled back too"
  end

  test "import reads a French Excel export saved as Windows-1252" do
    user = create_user
    org = user.organizations.first
    csv = "Désignation;Catégorie;MPN;Quantité;Emplacement\r\nRésistance 10k;Résistances;RC-10K;12;Étagère A\r\n"

    sign_in user
    import_csv(csv.encode("Windows-1252").b)

    assert_match(/1 created/, last_import_message)
    part = org.parts.find_by!(mpn: "RC-10K")
    assert_equal "Résistance 10k", part.name
    assert_equal "Résistances", part.category.name
    assert_equal 12, part.total_quantity
  end

  test "import assigns quantity to the named location, creating it if needed" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Existing Shelf")
    part = create_part(organization: org, category: category, mpn: "RES-10K")
    PartStorage.create!(part: part, storage_location: location, quantity: 5)

    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      Resistor 10k,Resistors,RES-10K,Existing Shelf,40
    CSV

    sign_in user
    assert_no_difference "StorageLocation.count" do
      import_csv(csv)
    end

    assert_equal 40, PartStorage.find_by(part: part, storage_location: location).quantity
  end

  test "import reconciles stock through the ledger as an adjustment, not a direct write" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Existing Shelf")
    part = create_part(organization: org, category: category, mpn: "RES-10K")
    PartStorage.create!(part: part, storage_location: location, quantity: 5)

    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      Resistor 10k,Resistors,RES-10K,Existing Shelf,40
    CSV

    sign_in user
    assert_difference -> { StockMovement.where(part: part).count } => 1 do
      import_csv(csv)
    end

    movement = StockMovement.where(part: part).order(:created_at, :id).last
    assert_equal "adjustment", movement.movement_type
    assert_equal 35, movement.quantity_delta
    assert_equal "Import", movement.reason
    assert_equal 40, PartStorage.find_by(part: part, storage_location: location).quantity
  end

  test "import records no movement when the sheet quantity already matches stock" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Existing Shelf")
    part = create_part(organization: org, category: category, mpn: "RES-10K")
    PartStorage.create!(part: part, storage_location: location, quantity: 40)

    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      Resistor 10k,Resistors,RES-10K,Existing Shelf,40
    CSV

    sign_in user
    assert_no_difference -> { StockMovement.count } do
      import_csv(csv)
    end
  end

  test "import keeps an existing part's fields the sheet doesn't state" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    part = create_part(
      organization: org, category: category, name: "Old name", mpn: "RES-10K", sku: "SKU-1",
      manufacturer: "Yageo", value: "10k", package_type: "0603", unit_price: 0.1,
      min_stock_threshold: 50, status: "discontinued"
    )

    # No SKU/manufacturer/price/threshold/status columns, and a blank Value cell.
    csv = <<~CSV
      Name,Category,MPN,Value
      Resistor 10k,Resistors,RES-10K,
    CSV

    sign_in user
    import_csv(csv)

    part.reload
    assert_equal "Resistor 10k", part.name
    assert_equal "SKU-1", part.sku
    assert_equal "Yageo", part.manufacturer
    assert_equal "10k", part.value
    assert_equal "0603", part.package_type
    assert_equal 0.1, part.unit_price.to_f
    assert_equal 50, part.min_stock_threshold
    assert_equal "discontinued", part.status
  end

  test "import updates an existing part's fields the sheet does state" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    part = create_part(organization: org, category: category, mpn: "RES-10K", unit_price: 0.1, min_stock_threshold: 50)

    csv = <<~CSV
      Name;Category;MPN;Unit Price;Min;Status
      Resistor 10k;Resistors;RES-10K;0,25;10;obsolete
    CSV

    sign_in user
    import_csv(csv)

    part.reload
    assert_equal 0.25, part.unit_price.to_f
    assert_equal 10, part.min_stock_threshold
    assert_equal "obsolete", part.status
  end

  test "import with a location but no quantity leaves that location's stock alone" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Shelf A")
    part = create_part(organization: org, category: category, mpn: "RES-10K")
    StockMovement.create!(organization: org, part: part, storage_location: location, movement_type: "in", quantity_delta: 40)

    csv = <<~CSV
      Name,Category,MPN,Location
      Resistor 10k,Resistors,RES-10K,Shelf A
    CSV

    sign_in user
    assert_no_difference -> { StockMovement.count } do
      import_csv(csv)
    end
    assert_equal 40, part.reload.total_quantity
  end

  test "import skips a row whose quantity isn't a whole number instead of emptying stock" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    location = create_storage_location(organization: org, name: "Shelf A")
    part = create_part(organization: org, category: category, mpn: "RES-10K")
    StockMovement.create!(organization: org, part: part, storage_location: location, movement_type: "in", quantity_delta: 40)

    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      Resistor 10k,Resistors,RES-10K,Shelf A,n/a
      Resistor 22k,Resistors,RES-22K,Shelf A,-5
    CSV

    sign_in user
    assert_no_difference [ "StockMovement.count", "Part.count" ] do
      import_csv(csv)
    end
    assert_equal 40, part.reload.total_quantity
    assert_match "2 skipped", last_import_message
  end

  test "import reuses an existing category whatever its case" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")

    csv = <<~CSV
      Name,Category
      Resistor 10k,resistors
    CSV

    sign_in user
    assert_no_difference -> { Category.count } do
      import_csv(csv)
    end
    assert_equal category, org.parts.find_by(name: "Resistor 10k").category
  end

  test "import finds a zone by code or full path, and skips a name several zones share" do
    user = create_user
    org = user.organizations.first
    create_category(organization: org, name: "Resistors")
    cabinet_a = create_storage_location(organization: org, name: "Cabinet A", location_type: "cabinet")
    cabinet_b = create_storage_location(organization: org, name: "Cabinet B", location_type: "cabinet")
    drawer_a = create_storage_location(organization: org, name: "Drawer 1", location_type: "drawer", parent: cabinet_a)
    drawer_b = create_storage_location(organization: org, name: "Drawer 1", location_type: "drawer", parent: cabinet_b, code: "B-D1")

    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      By path,Resistors,P-1,cabinet a > drawer 1,4
      By code,Resistors,P-2,b-d1,6
      Ambiguous,Resistors,P-3,Drawer 1,8
    CSV

    sign_in user
    assert_no_difference -> { StorageLocation.count } do
      import_csv(csv)
    end

    assert_match(/2 created, 0 updated, 1 skipped/, last_import_message)
    assert_equal 4, PartStorage.find_by(part: org.parts.find_by(mpn: "P-1"), storage_location: drawer_a).quantity
    assert_equal 6, PartStorage.find_by(part: org.parts.find_by(mpn: "P-2"), storage_location: drawer_b).quantity
    assert_nil org.parts.find_by(mpn: "P-3")
  end

  test "import looks storage zones up once, however many rows" do
    user = create_user
    org = user.organizations.first
    create_category(organization: org, name: "Resistors")
    create_storage_location(organization: org, name: "Shelf")
    sign_in user

    zone_lookups = lambda do |rows|
      csv = "Name,Category,MPN,Location,Quantity\n" +
        rows.times.map { |i| "Part #{i},Resistors,Q-#{SecureRandom.hex(4)},Shelf,#{i + 1}\n" }.join
      count = 0
      counter = ->(*, payload) { count += 1 if payload[:sql] =~ /\ASELECT.*FROM "storage_locations"/m && !payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        import_csv(csv)
      end
      count
    end

    assert_equal zone_lookups.call(1), zone_lookups.call(5)
  end

  test "import recreates a zone whose creating row was rolled back" do
    user = create_user
    org = user.organizations.first

    # The first row creates "New Bin", then its quantity is refused, rolling the
    # zone back with it; the next row must not reuse that discarded zone.
    csv = <<~CSV
      Name,Category,MPN,Location,Quantity
      Too many,Resistors,BIG-1,New Bin,99999999999
      Fine,Resistors,OK-1,New Bin,3
    CSV

    sign_in user
    import_csv(csv)

    assert_match(/1 created, 0 updated, 1 skipped/, last_import_message)
    bins = org.storage_locations.where(name: "New Bin")
    assert_equal 1, bins.count
    assert_equal 3, PartStorage.find_by(part: org.parts.find_by!(mpn: "OK-1"), storage_location: bins.first).quantity
  end

  test "import without a location column leaves stock untouched" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Resistors")
    create_part(organization: org, category: category, mpn: "RES-10K")

    csv = <<~CSV
      Name,Category,MPN
      Resistor 10k,Resistors,RES-10K
    CSV

    sign_in user
    assert_no_difference [ "StorageLocation.count", "PartStorage.count" ] do
      import_csv(csv)
    end
  end

  test "import refuses a CSV over the size limit without reading it" do
    user = create_user
    sign_in user

    stub_singleton(BomParser, :each_row, ->(*) { raise "the file must not be parsed" }) do
      file = csv_upload("x" * (BomParser::MAX_FILE_SIZE + 1))
      assert_no_difference "Part.count" do
        post import_parts_path, params: { file: file }
      end
    end

    assert_match(/too large/i, flash[:alert])
  end

  test "import runs in the background and the page follows it to its end" do
    user = create_user
    org = user.organizations.first
    sign_in user

    assert_enqueued_with(job: PartCsvImportJob) do
      post import_parts_path, params: { file: csv_upload("Name,Category,MPN\nResistor,Resistors,R-1\nCap,Capacitors,C-1\n") }
    end
    assert_redirected_to parts_path
    assert_match(/2 rows/, flash[:notice])
    part_import = org.part_imports.sole
    assert_equal [ "queued", 2, user ], [ part_import.status, part_import.total_rows, part_import.user ]
    assert File.exist?(part_import.file_path)

    get parts_path
    assert_equal part_import.id, inertia_props.dig("part_import", "id")

    get import_status_parts_path(part_import), as: :json
    assert_equal "queued", response.parsed_body["status"]
    assert_nil part_import.reload.seen_at, "an unfinished import isn't marked seen"

    perform_enqueued_jobs
    assert_not File.exist?(part_import.file_path), "the file is deleted once read"
    assert_equal 2, org.parts.count

    get import_status_parts_path(part_import), as: :json
    assert_equal "done", response.parsed_body["status"]
    assert_match(/2 created, 0 updated, 0 skipped/, response.parsed_body["message"])
    assert part_import.reload.seen_at

    get parts_path
    assert_nil inertia_props["part_import"], "a finished import is reported once"
    assert_equal "import", org.activity_events.newest_first.first.action
  end

  test "import status is only visible to the user who started the import" do
    user = create_user
    org = user.organizations.first
    other = create_user
    OrganizationMembership.create!(organization: org, user: other, role: "member")
    part_import = org.part_imports.create!(user: user, filename: "a.csv", total_rows: 1)

    sign_in other
    get import_status_parts_path(part_import), as: :json
    assert_response :not_found
  end

  test "import status gives up on an import whose worker died" do
    user = create_user
    part_import = user.organizations.first.part_imports.create!(user: user, filename: "a.csv", total_rows: 1, status: "running")
    part_import.update_column(:updated_at, (PartImport::STALLED_AFTER + 1.minute).ago)

    sign_in user
    get import_status_parts_path(part_import), as: :json
    assert_equal "failed", response.parsed_body["status"]
    assert_match(/went wrong/i, response.parsed_body["message"])
  end

  test "an import waiting its turn is not given up as stalled before a day" do
    user = create_user
    part_import = user.organizations.first.part_imports.create!(user: user, filename: "a.csv", total_rows: 1)
    part_import.update_column(:updated_at, (PartImport::STALLED_AFTER + 1.minute).ago)

    sign_in user
    get import_status_parts_path(part_import), as: :json
    assert_equal "queued", response.parsed_body["status"]

    part_import.update_column(:updated_at, (PartImport::QUEUED_FOR_AT_MOST + 1.minute).ago)
    get import_status_parts_path(part_import), as: :json
    assert_equal "failed", response.parsed_body["status"]
  end

  test "a user can't start an import while their previous one is unfinished" do
    user = create_user
    org = user.organizations.first
    sign_in user

    post import_parts_path, params: { file: csv_upload("Name,Category\nResistor,Resistors\n") }
    assert_no_enqueued_jobs(only: PartCsvImportJob) do
      post import_parts_path, params: { file: csv_upload("Name,Category\nCap,Capacitors\n") }
    end
    assert_match(/still running/, flash[:alert])
    assert_equal 1, org.part_imports.count

    # Once it's over (or given up), the next one starts.
    perform_enqueued_jobs
    assert_enqueued_with(job: PartCsvImportJob) do
      post import_parts_path, params: { file: csv_upload("Name,Category\nCap,Capacitors\n") }
    end
  end

  test "import refuses an empty sheet and one over the row cap" do
    user = create_user
    sign_in user

    assert_no_enqueued_jobs(only: PartCsvImportJob) do
      post import_parts_path, params: { file: csv_upload("Name,Category\n") }
      assert_match(/no row to import/i, flash[:alert])

      stub_const(PartImport, :MAX_ROWS, 2) do
        post import_parts_path, params: { file: csv_upload("Name,Category\na,b\nc,d\ne,f\n") }
      end
      assert_match(/3 rows/, flash[:alert])
    end
    assert_empty PartImport.all
  end

  test "import redirects with an alert when no file is given" do
    user = create_user
    sign_in user

    post import_parts_path
    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose a CSV file/, flash[:alert])
  end

  test "index advertises supplier lookup only when a key is configured" do
    user = create_user
    sign_in user

    get parts_path
    assert_equal false, inertia_props["supplier_lookup_enabled"]

    user.organizations.first.update!(mouser_api_key: "abc123")
    get parts_path
    assert_equal true, inertia_props["supplier_lookup_enabled"]
  end

  test "index advertises AI-assisted entry only when a Claude key is saved" do
    user = create_user
    sign_in user

    get parts_path
    assert_equal false, inertia_props["ai_entry_enabled"]

    user.organizations.first.update!(anthropic_api_key: "sk-ant-test")
    get parts_path
    assert_equal true, inertia_props["ai_entry_enabled"]
  end

  test "extract returns what Claude read from the uploaded files" do
    user = create_user
    org = user.organizations.first
    org.update!(anthropic_api_key: "sk-ant-test")
    sign_in user

    received = nil
    extraction = Object.new
    extraction.define_singleton_method(:extract) do |files, hint:|
      received = [ files.map(&:original_filename), hint ]
      { "name" => "Resistor 10k", "mpn" => "RC0603FR-0710KL" }
    end
    stub_singleton(PartExtraction, :new, ->(organization) { organization == org ? extraction : raise("wrong org") }) do
      post extract_parts_path, params: { files: [ ai_upload ], hint: "red drawer" }
    end

    assert_response :success
    assert_equal "Resistor 10k", JSON.parse(@response.body).dig("result", "name")
    assert_equal [ [ "label.png" ], "red drawer" ], received
  end

  test "extract explains a missing key or a refused file" do
    user = create_user
    sign_in user

    post extract_parts_path, params: { files: [ ai_upload ] }
    assert_response :unprocessable_entity
    assert_match(/Anthropic API key/, JSON.parse(@response.body)["error"])

    user.organizations.first.update!(anthropic_api_key: "sk-ant-test")
    post extract_parts_path, params: { files: [ ai_upload("hello", "text/plain", "notes.txt") ] }
    assert_response :unprocessable_entity
    assert_match(/notes\.txt/, JSON.parse(@response.body)["error"])
  end

  test "extract reports an upstream failure as a bad gateway" do
    user = create_user
    user.organizations.first.update!(anthropic_api_key: "sk-ant-test")
    sign_in user

    extraction = Object.new
    extraction.define_singleton_method(:extract) { |*, **| raise PartExtraction::Error, "Could not reach Anthropic." }
    stub_singleton(PartExtraction, :new, ->(*) { extraction }) do
      post extract_parts_path, params: { files: [ ai_upload ] }
    end

    assert_response :bad_gateway
    assert_equal "Could not reach Anthropic.", JSON.parse(@response.body)["error"]
  end

  test "extract answers 503 while the server's AI slots are taken" do
    user = create_user
    user.organizations.first.update!(anthropic_api_key: "sk-ant-test")
    sign_in user

    extraction = Object.new
    extraction.define_singleton_method(:extract) { |*, **| raise PartExtraction::BusyError, "Another AI read is running." }
    stub_singleton(PartExtraction, :new, ->(*) { extraction }) do
      post extract_parts_path, params: { files: [ ai_upload ] }
    end

    assert_response :service_unavailable
    assert_equal "Another AI read is running.", JSON.parse(@response.body)["error"]
  end

  test "viewers can't use AI-assisted entry" do
    owner = create_user
    org = owner.organizations.first
    org.update!(anthropic_api_key: "sk-ant-test")
    viewer = create_user
    OrganizationMembership.create!(user: viewer, organization: org, role: "viewer")
    sign_in viewer
    post switch_organization_path(org)

    called = false
    stub_singleton(PartExtraction, :new, ->(*) { called = true }) do
      post extract_parts_path, params: { files: [ ai_upload ] }
    end
    refute called
    assert_not_equal 200, @response.status
  end

  test "create keeps the datasheet AI-assisted entry read" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    sign_in user

    post parts_path, params: {
      part: { name: "NE555 timer", category_id: category.id },
      datasheet_file: ai_upload("%PDF-1.7\n", "application/pdf", "ne555.pdf")
    }

    part = org.parts.find_by!(name: "NE555 timer")
    assert part.datasheet.attached?
    assert_equal "ne555.pdf", part.datasheet.filename.to_s
  end

  test "lookup returns normalized catalog results as JSON" do
    user = create_user
    user.organizations.first.update!(mouser_api_key: "abc123")
    sign_in user

    result = SupplierCatalog::PartResult.new(mpn: "RC0805FR-0710KL", manufacturer: "YAGEO", provider: "mouser")
    stub_singleton(SupplierCatalog, :lookup, ->(*, **) { [ result ] }) do
      post lookup_parts_path, params: { mpn: "RC0805FR-0710KL" }
    end

    assert_response :success
    body = JSON.parse(@response.body)
    assert_equal "RC0805FR-0710KL", body["results"].first["mpn"]
    assert_equal "YAGEO", body["results"].first["manufacturer"]
  end

  test "lookup hands out each datasheet URL signed for the organization" do
    user = create_user
    org = user.organizations.first
    org.update!(mouser_api_key: "abc123")
    sign_in user

    result = SupplierCatalog::PartResult.new(mpn: "NE555", provider: "mouser", datasheet_url: "https://www.mouser.com/ds.pdf")
    stub_singleton(SupplierCatalog, :lookup, ->(*, **) { [ result ] }) do
      post lookup_parts_path, params: { mpn: "NE555" }
    end

    token = JSON.parse(@response.body)["results"].first["datasheet_token"]
    assert_equal "https://www.mouser.com/ds.pdf",
                 Rails.application.message_verifier("supplier_datasheet").verified(token, purpose: "datasheet-#{org.id}")
  end

  test "create fetches only a datasheet the lookup signed for this organization" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    sign_in user

    assert_no_enqueued_jobs(only: AttachRemotePartAssetsJob) do
      post parts_path, params: { part: { name: "Raw URL", category_id: category.id }, datasheet_url: "https://example.com/big.iso" }
      post parts_path, params: { part: { name: "Forged", category_id: category.id }, datasheet_token: "forged--token" }
      post parts_path, params: { part: { name: "Other org", category_id: category.id },
                                 datasheet_token: datasheet_token(create_organization, "https://www.mouser.com/ds.pdf") }
    end
    assert_equal 3, org.parts.where(name: [ "Raw URL", "Forged", "Other org" ]).count

    assert_enqueued_with(job: AttachRemotePartAssetsJob) do
      post parts_path, params: { part: { name: "Signed", category_id: category.id },
                                 datasheet_token: datasheet_token(org, "https://www.mouser.com/ds.pdf") }
    end
  end

  test "options searches the organization's parts, twenty at a time" do
    user = create_user
    org = user.organizations.first
    sign_in user
    category = create_category(organization: org)
    25.times { |i| create_part(organization: org, category: category, name: "Resistor #{i.to_s.rjust(2, '0')}") }
    capacitor = create_part(organization: org, category: category, name: "Capacitor", mpn: "GRM21", unit: "meter")
    create_part(organization: create_organization, name: "Resistor elsewhere")

    get options_parts_path, as: :json
    assert_equal PartsController::OPTIONS_LIMIT, response.parsed_body["parts"].size

    get options_parts_path(q: "grm"), as: :json
    assert_equal [ { "id" => capacitor.id, "reference" => capacitor.reference, "name" => "Capacitor", "unit" => "meter", "pack_size" => nil } ],
                 response.parsed_body["parts"]

    get options_parts_path(q: capacitor.ipn), as: :json
    assert_equal [ capacitor.id ], response.parsed_body["parts"].pluck("id") if capacitor.ipn.present?

    get options_parts_path(q: "elsewhere"), as: :json
    assert_empty response.parsed_body["parts"]
  end

  test "lookup rejects a blank part number" do
    user = create_user
    user.organizations.first.update!(mouser_api_key: "abc123")
    sign_in user

    post lookup_parts_path, params: { mpn: "  " }
    assert_response :unprocessable_entity
    assert_match(/Enter a part number/, JSON.parse(@response.body)["error"])
  end

  test "lookup reports when no catalog is configured" do
    user = create_user
    sign_in user

    post lookup_parts_path, params: { mpn: "RC0805" }
    assert_response :unprocessable_entity
    assert_match(/No supplier catalog is configured/, JSON.parse(@response.body)["error"])
  end

  test "lookup surfaces upstream failures as a bad gateway" do
    user = create_user
    user.organizations.first.update!(mouser_api_key: "abc123")
    sign_in user

    stub_singleton(SupplierCatalog, :lookup, ->(*, **) { raise SupplierCatalog::LookupError, "Mouser is down" }) do
      post lookup_parts_path, params: { mpn: "RC0805" }
    end
    assert_response :bad_gateway
    assert_match(/Mouser is down/, JSON.parse(@response.body)["error"])
  end

  test "create downloads the datasheet but hotlinks the supplier image URL" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    sign_in user

    download = SupplierCatalog::RemoteFile::Download.new(
      io: StringIO.new("%PDF-1.4 fake"), filename: "ds.pdf", content_type: "application/pdf"
    )

    # Only the datasheet is fetched server-side. Mouser's image CDN blocks
    # server-side downloads, so the image URL is stored and hotlinked instead.
    perform_enqueued_jobs do
      stub_singleton(SupplierCatalog::RemoteFile, :download, ->(*, **) { download }) do
        post parts_path, params: {
          part: { name: "Resistor 10k", category_id: category.id },
          datasheet_token: datasheet_token(org, "https://www.mouser.com/ds.pdf"),
          image_url: "https://www.mouser.com/img.png"
        }
      end
    end

    part = org.parts.find_by(name: "Resistor 10k")
    assert part.datasheet.attached?
    refute part.images.attached?, "supplier image is hotlinked, not downloaded"
    assert_equal "https://www.mouser.com/img.png", part.image_source_url
  end

  test "create drops a lookup image that isn't hosted by a supplier catalog" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)

    sign_in user
    post parts_path, params: {
      part: { name: "Resistor 10k", category_id: category.id },
      image_url: "https://tracker.example/pixel.png"
    }

    part = org.parts.find_by!(name: "Resistor 10k")
    assert_nil part.image_source_url
  end

  test "a hotlinked image from a host that is no longer allowed gets no thumbnail" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org, category: create_category(organization: org), name: "Legacy")
    part.update_column(:image_source_url, "https://tracker.example/pixel.png")

    sign_in user
    get parts_path

    assert_nil inertia_props["parts"].find { |p| p["id"] == part.id }["thumbnail_url"]
  end

  test "create exposes the hotlinked image as the thumbnail immediately" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    sign_in user

    # No download stub and no jobs: nothing is fetched for the image.
    post parts_path, params: {
      part: { name: "Resistor 10k", category_id: category.id },
      image_url: "https://www.mouser.com/img.png"
    }

    part = org.parts.find_by(name: "Resistor 10k")
    refute part.images.attached?
    assert_equal "https://www.mouser.com/img.png", part.image_source_url

    get parts_path
    part_json = inertia_props["parts"].find { |p| p["id"] == part.id }
    assert_equal "https://www.mouser.com/img.png", part_json["thumbnail_url"]
  end

  test "create attaches an uploaded image and it takes precedence over the supplier URL" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    sign_in user

    uploaded = Rack::Test::UploadedFile.new(
      StringIO.new("real-png-bytes"), "image/png", original_filename: "photo.png"
    )

    post parts_path, params: {
      part: { name: "Resistor 10k", category_id: category.id, images: [ uploaded ] },
      image_url: "https://www.mouser.com/img.png"
    }

    part = org.parts.find_by(name: "Resistor 10k")
    assert part.images.attached?, "uploaded image should attach"

    get parts_path
    part_json = inertia_props["parts"].find { |p| p["id"] == part.id }
    # The uploaded blob wins over the hotlink: a local, member-only file URL,
    # not the Mouser URL.
    assert_match %r{\A/files/}, part_json["thumbnail_url"]
    refute_equal "https://www.mouser.com/img.png", part_json["thumbnail_url"]
  end

  test "update downloads the datasheet but hotlinks the supplier image URL" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    sign_in user

    download = SupplierCatalog::RemoteFile::Download.new(
      io: StringIO.new("%PDF-1.4 fake"), filename: "ds.pdf", content_type: "application/pdf"
    )

    perform_enqueued_jobs do
      stub_singleton(SupplierCatalog::RemoteFile, :download, ->(*, **) { download }) do
        patch part_path(part), params: {
          part: { name: part.name, category_id: part.category_id },
          datasheet_token: datasheet_token(org, "https://www.mouser.com/ds.pdf"),
          image_url: "https://www.mouser.com/img.png"
        }
      end
    end

    part.reload
    assert part.datasheet.attached?
    refute part.images.attached?
    assert_equal "https://www.mouser.com/img.png", part.image_source_url
  end

  test "edit advertises supplier lookup based on configuration" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    sign_in user

    get edit_part_path(part)
    assert_equal false, inertia_props["supplier_lookup_enabled"]

    org.update!(mouser_api_key: "abc123")
    get edit_part_path(part)
    assert_equal true, inertia_props["supplier_lookup_enabled"]
  end

  test "create still succeeds when a remote asset download fails" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org)
    sign_in user

    stub_singleton(SupplierCatalog::RemoteFile, :download, ->(*, **) { nil }) do
      post parts_path, params: {
        part: { name: "Resistor 20k", category_id: category.id },
        datasheet_token: datasheet_token(org, "https://www.mouser.com/ds.pdf")
      }
    end

    part = org.parts.find_by(name: "Resistor 20k")
    assert part.present?
    refute part.datasheet.attached?
  end

  test "bulk_destroy deletes only the organization's selected parts" do
    user = create_user
    org = user.organizations.first
    keep = create_part(organization: org, name: "Keep")
    doomed = [ create_part(organization: org, name: "Doomed A"), create_part(organization: org, name: "Doomed B") ]
    foreign = create_part(organization: create_organization, name: "Foreign")

    sign_in user
    assert_difference -> { Part.count } => -2 do
      delete bulk_destroy_parts_path, params: { part_ids: doomed.map(&:id) + [ foreign.id ] }
    end

    assert_redirected_to parts_path
    assert Part.exists?(keep.id)
    assert Part.exists?(foreign.id), "must not touch another organization's parts"
    doomed.each { |part| refute Part.exists?(part.id) }
  end

  test "bulk_destroy skips parts with stock history and reports the count" do
    user = create_user
    org = user.organizations.first
    location = create_storage_location(organization: org)
    clean = create_part(organization: org, name: "Clean")
    with_history = create_part(organization: org, name: "With History")
    StockMovement.create!(
      organization: org, part: with_history, storage_location: location, user: user,
      movement_type: "in", quantity_delta: 10
    )

    sign_in user
    assert_difference -> { Part.count } => -1 do
      delete bulk_destroy_parts_path, params: { part_ids: [ clean.id, with_history.id ] }
    end

    assert_redirected_to parts_path
    follow_redirect!
    refute Part.exists?(clean.id)
    assert Part.exists?(with_history.id)
    assert_match(/1 part deleted successfully/i, flash[:notice])
    assert_match(/1 part could not be deleted/i, flash[:notice])
  end

  test "bulk_destroy redirects with an alert when nothing is selected" do
    user = create_user
    sign_in user

    delete bulk_destroy_parts_path, params: { part_ids: [] }
    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/select at least one part/i, flash[:alert])
    assert_match(/select at least one part/i, inertia_props["errors"]["base"])
  end

  test "bulk_move redirects with an alert when no destination is chosen" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)

    sign_in user
    assert_no_difference -> { StockMovement.count } do
      post bulk_move_parts_path, params: { part_ids: [ part.id ], storage_location_id: "" }
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose a destination/i, flash[:alert])
    assert_match(/choose a destination/i, inertia_props["errors"]["base"])
  end

  test "bulk_move rejects a destination from another organization" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    foreign_location = create_storage_location(organization: create_organization)

    sign_in user
    assert_no_difference -> { StockMovement.count } do
      post bulk_move_parts_path, params: { part_ids: [ part.id ], storage_location_id: foreign_location.id }
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose a destination/i, flash[:alert])
    assert_match(/choose a destination/i, inertia_props["errors"]["base"])
  end

  test "bulk_move relocates all stock into the destination via ledger movements" do
    user = create_user
    org = user.organizations.first
    source_a = create_storage_location(organization: org, name: "Drawer A")
    source_b = create_storage_location(organization: org, name: "Bin B")
    destination = create_storage_location(organization: org, name: "Shelf C")
    part = create_part(organization: org)
    PartStorage.create!(part: part, storage_location: source_a, quantity: 40)
    PartStorage.create!(part: part, storage_location: source_b, quantity: 10)

    sign_in user
    # Two sources → an out+in pair each.
    assert_difference -> { StockMovement.count } => 4 do
      post bulk_move_parts_path, params: { part_ids: [ part.id ], storage_location_id: destination.id }
    end

    assert_redirected_to parts_path
    assert_equal 0, PartStorage.find_by(part: part, storage_location: source_a).quantity
    assert_equal 0, PartStorage.find_by(part: part, storage_location: source_b).quantity
    assert_equal 50, PartStorage.find_by(part: part, storage_location: destination).quantity
    assert_equal 50, part.total_quantity
    assert part.stock_movements.all?(&:transfer), "a move isn't consumption"
  end

  test "bulk_move rolls a part back and reports it unmoved when a movement fails" do
    user = create_user
    org = user.organizations.first
    source = create_storage_location(organization: org, name: "Drawer A")
    destination = create_storage_location(organization: org, name: "Shelf C")
    part = create_part(organization: org)
    PartStorage.create!(part: part, storage_location: source, quantity: 40)

    # Let the "out" through, then fail the matching "in" (as stock changed by
    # another request would).
    calls = 0
    original = PartStorage.method(:find_or_create_by!)
    flaky = lambda do |*args, **kwargs, &blk|
      calls += 1
      raise ActiveRecord::RecordInvalid, PartStorage.new if calls == 2
      original.call(*args, **kwargs, &blk)
    end

    sign_in user
    stub_singleton(PartStorage, :find_or_create_by!, flaky) do
      assert_no_difference -> { StockMovement.count } do
        post bulk_move_parts_path, params: { part_ids: [ part.id ], storage_location_id: destination.id }
      end
    end

    assert_redirected_to parts_path
    assert_match(/for 0 parts/, flash[:notice])
    assert_equal 40, PartStorage.find_by(part: part, storage_location: source).quantity
  end

  test "bulk_move leaves stock already in the destination untouched" do
    user = create_user
    org = user.organizations.first
    source = create_storage_location(organization: org, name: "Drawer A")
    destination = create_storage_location(organization: org, name: "Shelf C")
    part = create_part(organization: org)
    PartStorage.create!(part: part, storage_location: source, quantity: 30)
    PartStorage.create!(part: part, storage_location: destination, quantity: 5)

    sign_in user
    assert_difference -> { StockMovement.count } => 2 do
      post bulk_move_parts_path, params: { part_ids: [ part.id ], storage_location_id: destination.id }
    end

    assert_equal 0, PartStorage.find_by(part: part, storage_location: source).quantity
    assert_equal 35, PartStorage.find_by(part: part, storage_location: destination).quantity
  end

  test "bulk_update_category sets the category on only the selected parts" do
    user = create_user
    org = user.organizations.first
    old_category = create_category(organization: org)
    new_category = create_category(organization: org, name: "Resistors")
    part_a = create_part(organization: org, category: old_category)
    part_b = create_part(organization: org, category: old_category)
    untouched = create_part(organization: org, category: old_category)

    sign_in user
    post bulk_update_category_parts_path, params: { part_ids: [ part_a.id, part_b.id ], category_id: new_category.id }

    assert_redirected_to parts_path
    assert_equal new_category.id, part_a.reload.category_id
    assert_equal new_category.id, part_b.reload.category_id
    assert_equal old_category.id, untouched.reload.category_id
  end

  test "bulk_update_category rejects a category from another organization" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    foreign_category = create_category(organization: create_organization)

    sign_in user
    post bulk_update_category_parts_path, params: { part_ids: [ part.id ], category_id: foreign_category.id }

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose a category/i, flash[:alert])
    assert_equal part.category_id, part.reload.category_id
    assert_match(/choose a category/i, inertia_props["errors"]["base"])
  end

  test "bulk_update_status sets the lifecycle status on the selected parts" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org, status: "active")

    sign_in user
    post bulk_update_status_parts_path, params: { part_ids: [ part.id ], status: "discontinued" }

    assert_redirected_to parts_path
    assert_equal "discontinued", part.reload.status
  end

  test "bulk edits write one summary event each to the activity log and touch the parts" do
    user = create_user
    org = user.organizations.first
    category = create_category(organization: org, name: "Capacitors")
    tag = create_tag(organization: org, name: "SMD")
    supplier = create_supplier(organization: org, name: "Mouser")
    parts = Array.new(2) { create_part(organization: org) }
    ids = parts.map(&:id)
    parts.each { |part| part.update_columns(updated_at: 2.days.ago) }

    sign_in user
    assert_difference -> { org.activity_events.count } => 5 do
      post bulk_update_category_parts_path, params: { part_ids: ids, category_id: category.id }
      post bulk_update_status_parts_path, params: { part_ids: ids, status: "discontinued" }
      post bulk_update_tags_parts_path, params: { part_ids: ids, tag_ids: [ tag.id ], mode: "add" }
      post bulk_update_tags_parts_path, params: { part_ids: ids, tag_ids: [ tag.id ], mode: "remove" }
      post bulk_assign_supplier_parts_path, params: { part_ids: ids, supplier_id: supplier.id }
    end

    events = org.activity_events.order(:id).last(5)
    assert_equal [ "update" ] * 5, events.map(&:action)
    assert_equal [ user.id ] * 5, events.map(&:user_id)
    assert_equal [ { "updated" => 2, "category" => "Capacitors" }, { "updated" => 2, "status" => "discontinued" },
                   { "updated" => 2, "tags_added" => [ "SMD" ] }, { "updated" => 2, "tags_removed" => [ "SMD" ] },
                   { "updated" => 2, "supplier" => "Mouser" } ], events.map(&:details)
    assert parts.all? { |part| part.reload.updated_at > 1.minute.ago }
  end

  test "bulk_update_status rejects an invalid status value" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org, status: "active")

    sign_in user
    post bulk_update_status_parts_path, params: { part_ids: [ part.id ], status: "vaporized" }

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/valid status/i, flash[:alert])
    assert_equal "active", part.reload.status
    assert_match(/valid status/i, inertia_props["errors"]["base"])
  end

  test "bulk_update_tags adds tags without duplicating existing links" do
    user = create_user
    org = user.organizations.first
    tag_a = create_tag(organization: org)
    tag_b = create_tag(organization: org)
    part = create_part(organization: org)
    part.part_tags.create!(tag: tag_a)

    sign_in user
    assert_difference -> { PartTag.count } => 1 do
      post bulk_update_tags_parts_path, params: { part_ids: [ part.id ], tag_ids: [ tag_a.id, tag_b.id ], mode: "add" }
    end

    assert_redirected_to parts_path
    assert_equal [ tag_a.id, tag_b.id ].sort, part.reload.tag_ids.sort
  end

  test "bulk_update_tags removes tags in remove mode" do
    user = create_user
    org = user.organizations.first
    tag_a = create_tag(organization: org)
    tag_b = create_tag(organization: org)
    part = create_part(organization: org)
    part.part_tags.create!(tag: tag_a)
    part.part_tags.create!(tag: tag_b)

    sign_in user
    assert_difference -> { PartTag.count } => -1 do
      post bulk_update_tags_parts_path, params: { part_ids: [ part.id ], tag_ids: [ tag_a.id ], mode: "remove" }
    end

    assert_redirected_to parts_path
    assert_equal [ tag_b.id ], part.reload.tag_ids
  end

  test "bulk_update_tags adds only the missing links across multiple parts" do
    user = create_user
    org = user.organizations.first
    tag_a = create_tag(organization: org)
    tag_b = create_tag(organization: org)
    part_with_a = create_part(organization: org)
    part_with_a.part_tags.create!(tag: tag_a)
    bare_part = create_part(organization: org)

    sign_in user
    # part_with_a is only missing tag_b, bare_part is missing both.
    assert_difference -> { PartTag.count } => 3 do
      post bulk_update_tags_parts_path,
        params: { part_ids: [ part_with_a.id, bare_part.id ], tag_ids: [ tag_a.id, tag_b.id ], mode: "add" }
    end

    assert_equal [ tag_a.id, tag_b.id ].sort, part_with_a.reload.tag_ids.sort
    assert_equal [ tag_a.id, tag_b.id ].sort, bare_part.reload.tag_ids.sort
  end

  test "bulk_update_tags redirects with an alert when no tag is chosen" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)

    sign_in user
    assert_no_difference -> { PartTag.count } do
      post bulk_update_tags_parts_path, params: { part_ids: [ part.id ], tag_ids: [], mode: "add" }
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose at least one tag/i, flash[:alert])
    assert_match(/choose at least one tag/i, inertia_props["errors"]["base"])
  end

  test "bulk_assign_supplier links and prefers the supplier for the selected parts" do
    user = create_user
    org = user.organizations.first
    supplier = create_supplier(organization: org)
    part = create_part(organization: org)

    sign_in user
    post bulk_assign_supplier_parts_path, params: { part_ids: [ part.id ], supplier_id: supplier.id }

    assert_redirected_to parts_path
    link = part.reload.part_suppliers.find_by(supplier: supplier)
    assert link.present?
    assert link.is_preferred?
  end

  test "bulk_assign_supplier assigns nothing when one link can't be saved" do
    user = create_user
    org = user.organizations.first
    supplier = create_supplier(organization: org)
    good = create_part(organization: org)
    broken = create_part(organization: org)
    link = PartSupplier.create!(part: broken, supplier: supplier)
    link.update_column(:url, "not a url") # invalid, so saving it again fails

    sign_in user
    post bulk_assign_supplier_parts_path, params: { part_ids: [ good.id, broken.id ], supplier_id: supplier.id }

    assert_redirected_to parts_path
    assert_match(/no supplier was assigned/i, flash[:alert])
    assert_not good.reload.part_suppliers.exists?(supplier: supplier)
  end

  test "bulk_assign_supplier demotes a previously preferred supplier" do
    user = create_user
    org = user.organizations.first
    old_supplier = create_supplier(organization: org, name: "Old Supplier")
    new_supplier = create_supplier(organization: org, name: "New Supplier")
    part = create_part(organization: org)
    part.part_suppliers.create!(supplier: old_supplier, is_preferred: true)

    sign_in user
    post bulk_assign_supplier_parts_path, params: { part_ids: [ part.id ], supplier_id: new_supplier.id }

    assert_redirected_to parts_path
    refute part.part_suppliers.find_by(supplier: old_supplier).is_preferred?
    assert part.part_suppliers.find_by(supplier: new_supplier).is_preferred?
  end

  test "bulk_assign_supplier rejects a supplier from another organization" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    foreign_supplier = create_supplier(organization: create_organization)

    sign_in user
    assert_no_difference -> { PartSupplier.count } do
      post bulk_assign_supplier_parts_path, params: { part_ids: [ part.id ], supplier_id: foreign_supplier.id }
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose a supplier/i, flash[:alert])
    assert_match(/choose a supplier/i, inertia_props["errors"]["base"])
  end

  test "bulk_assign_supplier redirects with an alert when no supplier is chosen" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)

    sign_in user
    assert_no_difference -> { PartSupplier.count } do
      post bulk_assign_supplier_parts_path, params: { part_ids: [ part.id ], supplier_id: "" }
    end

    assert_redirected_to parts_path
    follow_redirect!
    assert_match(/choose a supplier/i, flash[:alert])
    assert_match(/choose a supplier/i, inertia_props["errors"]["base"])
  end

  test "update ignores tags from another organization" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    own_tag = create_tag(organization: org, name: "own")
    foreign_tag = create_tag(organization: create_user.organizations.first, name: "foreign")

    sign_in user
    patch part_path(part), params: { part: { name: part.name, category_id: part.category_id, tag_ids: [ own_tag.id, foreign_tag.id ] } }

    assert_response :redirect
    assert_equal [ own_tag ], part.reload.tags
  end

  test "a rejected update keeps the part's previous tags" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    old_tag = create_tag(organization: org, name: "old")
    part.tags << old_tag

    sign_in user
    patch part_path(part), params: { part: { name: "", category_id: part.category_id, tag_ids: [ create_tag(organization: org, name: "new").id ] } }

    assert_equal [ old_tag ], part.reload.tags
  end

  private

  def ai_upload(data = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 16), type = "image/png", name = "label.png")
    file = Tempfile.new([ "upload", File.extname(name) ])
    file.binmode
    file.write(data)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, type, true, original_filename: name)
  end

  def csv_upload(content)
    file = Tempfile.new([ "import", ".csv" ], binmode: true)
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, "text/csv")
  end

  # Posts a CSV to the import and runs the background job it enqueues.
  def import_csv(content)
    perform_enqueued_jobs { post import_parts_path, params: { file: csv_upload(content) } }
  end

  # What the inventory page tells the user once the last import is over.
  def last_import_message
    PartImport.order(:id).last&.message
  end

  def inertia_props
    JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])["props"]
  end

  test "update saves a supplier link's price breaks and clears them" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    link = PartSupplier.create!(part: part, supplier: create_supplier(organization: org), unit_price: 0.1)

    sign_in user
    patch part_path(part), as: :json, params: { part: {
      name: part.name, category_id: part.category_id,
      part_suppliers_attributes: [ { id: link.id, price_breaks: [ { quantity: "100", unit_price: "0.05" }, { quantity: "10", unit_price: "0.08" } ] } ]
    } }
    assert_equal [ [ 10, "0.08" ], [ 100, "0.05" ] ], link.reload.price_breaks.map { |row| [ row["quantity"], row["unit_price"] ] }

    patch part_path(part), as: :json, params: { part: {
      name: part.name, category_id: part.category_id,
      part_suppliers_attributes: [ { id: link.id, price_breaks: [] } ]
    } }
    assert_equal [], link.reload.price_breaks
  end

  test "update refuses unreadable price breaks" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    link = PartSupplier.create!(part: part, supplier: create_supplier(organization: org))

    sign_in user
    patch part_path(part), as: :json, params: { part: {
      name: part.name, category_id: part.category_id,
      part_suppliers_attributes: [ { id: link.id, price_breaks: [ { quantity: "lots", unit_price: "1" } ] } ]
    } }
    assert_equal [], link.reload.price_breaks
  end

  test "show sends the price breaks and the purchase price history" do
    user = create_user
    org = user.organizations.first
    part = create_part(organization: org)
    supplier = create_supplier(organization: org, name: "Mouser")
    PartSupplier.create!(part: part, supplier: supplier, unit_price: 0.1, is_preferred: true,
                         price_breaks: [ { quantity: 100, unit_price: "0.0425" } ])
    first = create_order(organization: org, supplier: supplier, reference: "PO-A", ordered_at: Date.new(2026, 1, 5))
    first.order_lines.create!(part: part, quantity: 100, unit_price: "0.045")
    second = create_order(organization: org, supplier: supplier, reference: "PO-B", ordered_at: Date.new(2026, 7, 5))
    second.order_lines.create!(part: part, quantity: 200, unit_price: "0.04")
    create_order(organization: org, supplier: supplier, status: "cancelled").order_lines.create!(part: part, quantity: 1, unit_price: 9)

    sign_in user
    get part_path(part), headers: { "Accept" => "application/json" }

    body = JSON.parse(response.body)
    assert_equal [ { "quantity" => 100, "unit_price" => 0.0425 } ], body["part"]["part_suppliers"].first["price_breaks"]
    assert_equal [ [ "PO-A", "2026-01-05", 0.045, "Mouser" ], [ "PO-B", "2026-07-05", 0.04, "Mouser" ] ],
                 body["price_history"].map { |entry| entry.values_at("order_reference", "date", "unit_price", "supplier_name") }
  end

  # What PartsController#lookup hands the form for a datasheet URL.
  def datasheet_token(organization, url)
    Rails.application.message_verifier("supplier_datasheet").generate(url, purpose: "datasheet-#{organization.id}", expires_in: 1.day)
  end
end
