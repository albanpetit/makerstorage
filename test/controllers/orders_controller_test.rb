require "test_helper"

class OrdersControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = create_user
    @org = @user.organizations.first
    @category = create_category(organization: @org)
    @location = create_storage_location(organization: @org)
    @supplier = create_supplier(organization: @org)
    @part = create_part(organization: @org, category: @category, name: "Resistor 10k", mpn: "RC0805-10K")
    @part.part_storages.create!(storage_location: @location, quantity: 0)
  end

  test "redirects a signed-out visitor to login" do
    get orders_path
    assert_redirected_to new_user_session_path
  end

  test "index lists the organization's orders" do
    create_order(organization: @org, supplier: @supplier, reference: "PO-A", status: "pending")
    sign_in @user
    get orders_path
    assert_response :success
  end

  test "create builds a pending order with an auto-generated reference" do
    sign_in @user
    # Midday UTC: the same date in the organization's time zone.
    travel_to Time.utc(2026, 10, 8, 12, 0) do
      assert_difference -> { Order.count } => 1 do
        post orders_path, params: { order: { supplier_id: @supplier.id } }
      end
    end

    order = Order.order(:created_at).last
    assert_redirected_to order_path(order)
    assert_equal "pending", order.status
    assert_equal @supplier, order.supplier
    assert_match(/\APO-/, order.reference)
    assert_equal Date.new(2026, 10, 8), order.ordered_at
  end

  test "create dates the order in the organization's time zone, not the server's" do
    @org.update!(timezone: "Pacific/Auckland")
    sign_in @user

    # 20:00 UTC on Oct 8 is already Oct 9 in Auckland.
    travel_to Time.utc(2026, 10, 8, 20, 0) do
      post orders_path, params: { order: { supplier_id: @supplier.id } }
    end

    order = Order.order(:id).last
    assert_equal Date.new(2026, 10, 9), order.ordered_at
    assert_equal "PO-20261009-#{@supplier.id}", order.reference
  end

  test "create without a supplier re-prompts" do
    sign_in @user
    assert_no_difference -> { Order.count } do
      post orders_path, params: { order: { supplier_id: "" } }
    end
    assert_redirected_to orders_path
    assert_match(/supplier/i, flash[:alert])
  end

  test "create always starts the order as pending" do
    sign_in @user

    post orders_path, params: { order: { supplier_id: @supplier.id, status: "received" } }

    assert_equal "pending", Order.order(:id).last.status
  end

  test "update refuses to re-open a received order" do
    order = create_order(organization: @org, supplier: @supplier, status: "received", reference: "PO-1")
    sign_in @user

    patch order_path(order), params: { order: { status: "pending" } }

    assert_redirected_to order_path(order)
    assert_equal "received", order.reload.status
    assert_match(/received/i, flash[:alert])
  end

  test "update refuses to edit a received or cancelled order's details" do
    other_supplier = create_supplier(organization: @org)
    sign_in @user

    %w[received cancelled].each do |status|
      order = create_order(organization: @org, supplier: @supplier, status: status, reference: "PO-#{status}", notes: "Original")

      patch order_path(order), params: { order: { supplier_id: other_supplier.id, reference: "PO-NEW", notes: "Rewritten" } }

      assert_redirected_to order_path(order)
      assert_match(/can no longer be edited/, flash[:alert])
      order.reload
      assert_equal [ @supplier, "PO-#{status}", "Original" ], [ order.supplier, order.reference, order.notes ]
    end
  end

  test "update can cancel an open order" do
    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    sign_in @user

    patch order_path(order), params: { order: { status: "cancelled" } }

    assert_equal "cancelled", order.reload.status
  end

  test "update changes metadata but refuses to receive via a plain status write" do
    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    sign_in @user

    patch order_path(order), params: { order: { notes: "rush" } }
    assert_equal "rush", order.reload.notes

    patch order_path(order), params: { order: { status: "received" } }
    assert_equal "pending", order.reload.status
    assert_match(/mark received/i, flash[:alert])
  end

  test "advance moves the order forward and credits stock on receipt" do
    order = create_order(organization: @org, supplier: @supplier, status: "shipped", reference: "PO-1")
    order.order_lines.create!(part: @part, quantity: 30, unit_price: 0.02)
    sign_in @user

    assert_difference -> { StockMovement.count } => 1 do
      patch advance_order_path(order)
    end
    assert_equal "received", order.reload.status
    assert_equal 30, @part.reload.total_quantity
  end

  test "import_project full pulls every matched BOM line into the order" do
    cap = create_part(organization: @org, category: @category, name: "Cap 100nF", sku: "CAP")
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    project.project_lines.create!(part: @part, quantity: 5, match_type: "mpn")
    project.project_lines.create!(part: cap, quantity: 3, match_type: "sku")
    project.project_lines.create!(part: nil, quantity: 2, match_type: "none", raw_reference: "UNKNOWN")

    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    sign_in @user

    assert_difference -> { OrderLine.count } => 2 do
      post import_project_order_path(order), params: { project_id: project.id, mode: "full" }
    end
    assert_match(/imported 2 lines/i, flash[:notice])
    assert_match(/no matching part/i, flash[:alert])
    assert_equal 5, order.order_lines.find_by(part: @part).quantity
  end

  test "import_project shortfall orders only the uncovered quantity and tops up existing lines" do
    stock(@part, 2)
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    project.project_lines.create!(part: @part, quantity: 5, match_type: "mpn")

    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    order.order_lines.create!(part: @part, quantity: 1, unit_price: 0.1)
    sign_in @user

    assert_no_difference -> { OrderLine.count } do
      post import_project_order_path(order), params: { project_id: project.id, mode: "shortfall" }
    end
    # shortfall = 5 required - 2 in stock = 3, added onto the existing quantity of 1.
    assert_equal 4, order.order_lines.find_by(part: @part).quantity
  end

  test "import_project shortfall sums a part listed on several BOM lines" do
    stock(@part, 2)
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    project.project_lines.create!(part: @part, quantity: 3, match_type: "mpn")
    project.project_lines.create!(part: @part, quantity: 3, match_type: "manual")

    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    sign_in @user

    assert_difference -> { OrderLine.count } => 1 do
      post import_project_order_path(order), params: { project_id: project.id, mode: "shortfall" }
    end
    # 3 + 3 required - 2 in stock = 4, ordered once rather than 1 + 1 per line.
    assert_equal 4, order.order_lines.find_by(part: @part).quantity
  end

  test "import_project topping up a split line credits the full quantity on receipt" do
    drawer = create_storage_location(organization: @org, name: "Drawer")
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    project.project_lines.create!(part: @part, quantity: 5, match_type: "mpn")

    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    line = order.order_lines.create!(part: @part, quantity: 10, unit_price: 0.1)
    line.allocations.create!(storage_location: drawer, quantity: 10)
    sign_in @user

    post import_project_order_path(order), params: { project_id: project.id, mode: "full" }
    assert_equal 15, line.reload.quantity
    assert_empty line.allocations, "the split sized for 10 must not survive the top-up"

    2.times { patch advance_order_path(order) }
    assert_equal "received", order.reload.status
    assert_equal 15, @part.reload.total_quantity
  end

  test "destroy removes the order" do
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-1")
    sign_in @user
    assert_difference -> { Order.count } => -1 do
      delete order_path(order)
    end
    assert_redirected_to orders_path
  end

  test "show sends the inventory pick-list after rendering, organization parts only" do
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-A")
    create_part(organization: create_organization, name: "Foreign part")
    sign_in @user

    get order_path(order)
    page = JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])
    assert_not page["props"].key?("parts")
    assert_includes page["deferredProps"].values.flatten, "parts"

    get order_path(order), headers: { "X-Inertia" => "true", "X-Inertia-Version" => page["version"].to_s,
                                      "X-Inertia-Partial-Component" => "orders/show", "X-Inertia-Partial-Data" => "parts" }
    assert_equal [ { "id" => @part.id, "reference" => "RC0805-10K", "name" => "Resistor 10k", "mpn" => "RC0805-10K", "sku" => nil } ],
                 JSON.parse(@response.body)["props"]["parts"]
  end

  test "show gives coded boxes their next bag code in box & bag mode only" do
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-B")
    box = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    box.add_bags!(2)
    sign_in @user

    zones = ->(org_mode) do
      @org.update_columns(ipn_generation_mode: org_mode)
      get order_path(order)
      page = JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])
      page["props"]["storage_locations"].index_by { |zone| zone["name"] }
    end

    box_bag = zones.call("box_bag")
    assert_equal "A-3", box_bag["Box A"]["next_bag_code"]
    assert_not box_bag["Bag A-1"].key?("next_bag_code")
    assert box_bag["Bag A-1"].key?("parent_id")

    assert_not zones.call("manual")["Box A"].key?("next_bag_code")
  end

  test "does not expose another organization's order" do
    other = create_organization
    other_supplier = create_supplier(organization: other)
    foreign = create_order(organization: other, supplier: other_supplier, reference: "PO-X")
    sign_in @user
    get order_path(foreign)
    assert_response :not_found
  end

  test "viewers cannot create an order" do
    viewer = create_user
    OrganizationMembership.create!(organization: @org, user: viewer, role: "viewer")
    sign_in viewer
    post "/organizations/#{@org.id}/switch"

    assert_no_difference -> { Order.count } do
      post orders_path, params: { order: { supplier_id: @supplier.id } }
    end
    assert_match(/read-only/i, flash[:alert])
  end

  test "push_to_cart builds a Mouser cart from lines with a Mouser SKU" do
    mouser, = Supplier.ensure_catalog_provider(@org, "mouser")
    @part.part_suppliers.create!(supplier: mouser, supplier_sku: "603-RC0805")
    order = create_order(organization: @org, supplier: mouser, status: "pending", reference: "PO-1")
    order.order_lines.create!(part: @part, quantity: 3)
    @org.update!(mouser_order_api_key: "order-key")
    sign_in @user

    cart = SupplierCatalog::CartResult.new(cart_key: "abc", merchandise_total: "1.50", currency: "EUR", lines: [])
    fake = FakeOrderClient.new(cart: cart)
    stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { fake }) do
      post push_to_cart_order_path(order)
    end
    assert_match(/built a mouser cart/i, flash[:notice])
  end

  test "push_to_cart without the order key prompts to configure it" do
    mouser, = Supplier.ensure_catalog_provider(@org, "mouser")
    order = create_order(organization: @org, supplier: mouser, status: "pending", reference: "PO-1")
    sign_in @user
    post push_to_cart_order_path(order)
    assert_match(/order api key/i, flash[:alert])
  end

  test "import_supplier_order creates an order and reconciles new parts" do
    @org.update!(mouser_order_api_key: "order-key")
    sign_in @user

    result = SupplierCatalog::OrderResult.new(
      order_number: "9988", status: "Shipped", placed_at: "2026-07-01", total: "5.0", currency: "EUR",
      lines: [
        SupplierCatalog::OrderLineResult.new(
          mpn: "NEW-IC-1", manufacturer: "ACME", supplier_sku: "603-new",
          description: "New op-amp", quantity: 10, unit_price: "0.50"
        )
      ]
    )
    fake = FakeOrderClient.new(order: result)

    assert_difference -> { Order.count } => 1, -> { Part.count } => 1 do
      stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { fake }) do
        post import_supplier_order_orders_path, params: { order_number: "9988" }
      end
    end

    order = Order.order(:created_at).last
    assert_equal "9988", order.reference
    assert_equal 10, order.order_lines.first.quantity
    assert_redirected_to order_path(order)
  end

  test "import_supplier_order fills the parts it created from the catalogs when one is set up" do
    @org.update!(mouser_order_api_key: "order-key", mouser_api_key: "search-key")
    sign_in @user

    result = SupplierCatalog::OrderResult.new(
      order_number: "9991", status: "Shipped", placed_at: "2026-07-01", total: "5.0", currency: "EUR",
      lines: [ SupplierCatalog::OrderLineResult.new(mpn: "NEW-IC-9", supplier_sku: "603-new9", description: "New LDO", quantity: 3, unit_price: "1.00") ]
    )
    fake = FakeOrderClient.new(order: result)

    assert_enqueued_with(job: PartCatalogRefreshJob) do
      stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { fake }) do
        post import_supplier_order_orders_path, params: { order_number: "9991" }
      end
    end
    assert_equal "Uncategorized", @org.parts.find_by!(mpn: "NEW-IC-9").category.name
  end

  test "import_lcsc_order turns an LCSC order file into an order, matching parts by LCSC number" do
    existing = create_part(organization: @org, category: create_category(organization: @org), mpn: "0603WAF1002T5E")
    sign_in @user

    assert_difference -> { Order.count } => 1, -> { Part.count } => 1 do
      post import_lcsc_order_orders_path, params: { file: fixture_file_upload("lcsc_order.csv", "text/csv"), reference: "WM2412070001" }
    end

    order = Order.find_by!(reference: "WM2412070001")
    assert_equal "lcsc", order.supplier.catalog_provider
    assert_equal [ 5, 100 ], order.order_lines.order(:id).map(&:quantity)
    assert_equal existing, order.order_lines.order(:id).last.part
    assert_equal "C701334", @org.parts.find_by!(mpn: "ESP32-S2-WROVER-I-N4R2").part_suppliers.sole.supplier_sku
    assert_redirected_to order_path(order)

    assert_no_difference -> { Order.count } do
      post import_lcsc_order_orders_path, params: { file: fixture_file_upload("lcsc_order.csv", "text/csv"), reference: "WM2412070001" }
    end
  end

  test "import_lcsc_order names the order after the file and refuses another file" do
    sign_in @user

    post import_lcsc_order_orders_path, params: { file: fixture_file_upload("lcsc_order.csv", "text/csv") }
    assert Order.exists?(reference: "lcsc_order")

    post import_lcsc_order_orders_path, params: { file: fixture_file_upload("lcsc_order.csv", "text/csv"), reference: "" }
    assert flash[:alert].present?, "the same file again is already imported"
    assert_redirected_to orders_path

    post import_lcsc_order_orders_path
    assert_equal I18n.t("flash.orders.choose_an_lcsc_order_file"), flash[:alert]
  end

  test "import_supplier_order matches a supplier sku only at that supplier" do
    @org.update!(mouser_order_api_key: "order-key")
    other_supplier = create_supplier(organization: @org, name: "Farnell")
    unrelated = create_part(organization: @org, category: create_category(organization: @org))
    unrelated.part_suppliers.create!(supplier: other_supplier, supplier_sku: "603-shared")
    sign_in @user

    result = SupplierCatalog::OrderResult.new(
      order_number: "9990", status: "Shipped", placed_at: "2026-07-01", total: "1.0", currency: "EUR",
      lines: [ SupplierCatalog::OrderLineResult.new(supplier_sku: "603-shared", description: "Mouser diode", quantity: 2, unit_price: "0.50") ]
    )
    fake = FakeOrderClient.new(order: result)

    assert_difference -> { Part.count } => 1 do
      stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { fake }) do
        post import_supplier_order_orders_path, params: { order_number: "9990" }
      end
    end

    assert_not_equal unrelated, Order.find_by!(reference: "9990").order_lines.first.part
  end

  test "import_supplier_order files new parts under an existing uncategorized category whatever its case" do
    @org.update!(mouser_order_api_key: "order-key")
    existing = create_category(organization: @org, name: "uncategorized")
    sign_in @user

    result = SupplierCatalog::OrderResult.new(
      order_number: "9989", status: "Shipped", placed_at: "2026-07-01", total: "5.0", currency: "EUR",
      lines: [ SupplierCatalog::OrderLineResult.new(mpn: "NEW-IC-2", supplier_sku: "603-new2", description: "New regulator", quantity: 3, unit_price: "1.00") ]
    )
    fake = FakeOrderClient.new(order: result)

    assert_no_difference -> { Category.count } do
      stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { fake }) do
        post import_supplier_order_orders_path, params: { order_number: "9989" }
      end
    end

    assert_equal existing, @org.parts.find_by!(mpn: "NEW-IC-2").category
  end

  test "import_supplier_order refuses a duplicate reference" do
    @org.update!(mouser_order_api_key: "order-key")
    mouser, = Supplier.ensure_catalog_provider(@org, "mouser")
    create_order(organization: @org, supplier: mouser, reference: "9988")
    sign_in @user

    result = SupplierCatalog::OrderResult.new(order_number: "9988", lines: [
      SupplierCatalog::OrderLineResult.new(mpn: "X", quantity: 1)
    ])
    fake = FakeOrderClient.new(order: result)

    assert_no_difference -> { Order.count } do
      stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { fake }) do
        post import_supplier_order_orders_path, params: { order_number: "9988" }
      end
    end
    assert_match(/already been imported/i, flash[:alert])
  end

  test "import_supplier_order via digikey imports and reconciles a new part" do
    @org.update!(
      digikey_client_id: "cid", digikey_client_secret: "csecret",
      digikey_access_token: "acc", digikey_refresh_token: "ref", digikey_token_expires_at: 1.hour.from_now
    )
    sign_in @user

    result = SupplierCatalog::OrderResult.new(
      order_number: "DK-77", status: "Shipped", placed_at: "2026-07-01", lines: [
        SupplierCatalog::OrderLineResult.new(
          mpn: "DK-NEW", manufacturer: "Microchip", supplier_sku: "DK-NEW-ND",
          description: "MCU", quantity: 5, unit_price: "1.00"
        )
      ]
    )
    fake = FakeOrderClient.new(order: result)

    assert_difference -> { Order.count } => 1, -> { Part.count } => 1 do
      stub_singleton(SupplierCatalog, :digikey_order_client, ->(_org) { fake }) do
        post import_supplier_order_orders_path, params: { provider: "digikey", order_number: "DK-77" }
      end
    end

    order = Order.order(:created_at).last
    assert_equal "DK-77", order.reference
    assert_match(/DigiKey/, order.notes.to_s)
  end

  test "import_supplier_order via digikey reports a malformed order number instead of failing" do
    @org.update!(
      digikey_client_id: "cid", digikey_client_secret: "csecret",
      digikey_access_token: "acc", digikey_refresh_token: "ref", digikey_token_expires_at: 1.hour.from_now
    )
    sign_in @user

    assert_no_difference -> { Order.count } do
      post import_supplier_order_orders_path, params: { provider: "digikey", order_number: "12 34" }
    end
    assert_redirected_to orders_path
    assert_match(/sales order number/, flash[:alert])
  end

  test "import_supplier_order via digikey prompts to connect when no account" do
    sign_in @user
    post import_supplier_order_orders_path, params: { provider: "digikey", order_number: "DK-1" }
    assert_match(/connect your digikey account/i, flash[:alert])
  end

  test "assign_storage presets one full-quantity allocation per line" do
    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-2")
    cap = create_part(organization: @org, category: @category, name: "Cap 100nF")
    order.order_lines.create!(part: @part, quantity: 5)
    order.order_lines.create!(part: cap, quantity: 3)
    zone = create_storage_location(organization: @org, name: "Shelf X")
    sign_in @user

    post assign_storage_order_path(order), params: { storage_location_id: zone.id }

    order.order_lines.each do |line|
      assert_equal 1, line.allocations.count
      assert_equal line.quantity, line.allocations.first.quantity
      assert_equal zone, line.allocations.first.storage_location
    end
  end

  test "assign_bags fills unsplit lines from the bags their parts are in" do
    @org.update!(ipn_generation_mode: "box_bag")
    box = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    bag = box.add_bags!(1).first
    bagged = create_part(organization: @org, category: @category, name: "Bagged")
    assert_equal bag, bagged.bag
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-BAGS")
    line = order.order_lines.create!(part: bagged, quantity: 4)
    order.order_lines.create!(part: @part, quantity: 2)
    sign_in @user

    post assign_bags_order_path(order)

    assert_redirected_to order_path(order)
    assert_equal "1 line set to the bag its component is in. 1 line has no component in a bag.", flash[:notice]
    assert_equal [ [ bag.id, 4 ] ], line.allocations.map { |a| [ a.storage_location_id, a.quantity ] }
  end

  test "assign_new_bags adds a bag in the chosen box for each part without one" do
    @org.update!(ipn_generation_mode: "box_bag")
    box = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-NEW")
    line = order.order_lines.create!(part: @part, quantity: 4)
    sign_in @user

    get order_path(order)
    page = JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])
    assert_equal({ "existing" => 0, "new" => 1, "kept" => 0 }, page["props"]["bag_plan"])

    assert_difference -> { ActivityEvent.count } => 1 do
      post assign_new_bags_order_path(order), params: { box_id: box.id }
    end

    assert_redirected_to order_path(order)
    assert_equal "1 new bag added to Box A for a component without one.", flash[:notice]
    assert_equal "A-1", @part.reload.ipn
    assert_equal [ [ @part.bag_id, 4 ] ], line.allocations.map { |a| [ a.storage_location_id, a.quantity ] }
  end

  test "assign_new_bags needs box & bag numbering and a coded box of the organization" do
    box = create_storage_location(organization: @org, name: "Box A", location_type: "box", code: "A")
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-NEW2")
    order.order_lines.create!(part: @part, quantity: 4)
    sign_in @user

    get order_path(order)
    page = JSON.parse(@response.body[/data-page="app" type="application\/json"[^>]*>(.*?)<\/script>/m, 1])
    assert_nil page["props"]["bag_plan"]
    post assign_new_bags_order_path(order), params: { box_id: box.id }
    assert_match(/Box & bag/, flash[:alert])

    @org.update!(ipn_generation_mode: "box_bag")
    foreign = create_storage_location(organization: create_organization, name: "Foreign", location_type: "box", code: "Z")
    uncoded = create_storage_location(organization: @org, name: "No code", location_type: "box")
    [ foreign, uncoded ].each do |target|
      assert_no_difference -> { StorageLocation.count } do
        post assign_new_bags_order_path(order), params: { box_id: target.id }
      end
      assert_match(/choose a box/i, flash[:alert])
    end
  end

  test "assign_bags is refused to viewers and on a received order" do
    order = create_order(organization: @org, supplier: @supplier, reference: "PO-BAGS2")
    viewer = create_user
    OrganizationMembership.create!(organization: @org, user: viewer, role: "viewer")
    sign_in viewer
    post "/organizations/#{@org.id}/switch"
    order.order_lines.create!(part: @part, quantity: 2)
    assert_no_difference -> { OrderLineAllocation.count } do
      post assign_bags_order_path(order)
    end
    assert_match(/read-only/i, flash[:alert])

    order.update_columns(status: "received")
    sign_in @user
    post assign_bags_order_path(order)
    assert_match(/received/i, flash[:alert])
  end

  test "advancing a bulk-assigned order credits stock into the chosen zone" do
    order = create_order(organization: @org, supplier: @supplier, status: "shipped", reference: "PO-3")
    order.order_lines.create!(part: @part, quantity: 5)
    zone = create_storage_location(organization: @org, name: "Shelf Y")
    sign_in @user

    post assign_storage_order_path(order), params: { storage_location_id: zone.id }
    patch advance_order_path(order)

    assert_equal "received", order.reload.status
    assert_equal 5, PartStorage.find_by(part: @part, storage_location: zone).quantity
  end

  test "import_project imports nothing when a line can't be saved" do
    cap = create_part(organization: @org, category: @category, name: "Cap 100nF", sku: "CAP")
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    project.project_lines.create!(part: cap, quantity: 3, match_type: "sku")
    project.project_lines.create!(part: @part, quantity: 5, match_type: "mpn")

    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    # Topping this line up would push it past the largest storable quantity.
    order.order_lines.create!(part: @part, quantity: ApplicationRecord::MAX_INTEGER, unit_price: 0.1)
    sign_in @user

    assert_no_difference -> { OrderLine.count } do
      post import_project_order_path(order), params: { project_id: project.id, mode: "full" }
    end
    assert_redirected_to order_path(order)
    assert_match(/nothing was imported/i, flash[:alert])
    assert_equal ApplicationRecord::MAX_INTEGER, order.order_lines.find_by(part: @part).quantity
  end

  private

  # Stands in for a configured SupplierCatalog::Mouser order client.
  test "create with a reference taken re-prompts" do
    create_order(organization: @org, supplier: @supplier, reference: "PO-TAKEN")
    sign_in @user

    assert_no_difference -> { Order.count } do
      post orders_path, params: { order: { supplier_id: @supplier.id, reference: "PO-TAKEN" } }
    end
    assert_redirected_to orders_path
    assert flash[:alert].present?
  end

  test "update re-prompts on an invalid change" do
    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    sign_in @user

    patch order_path(order), params: { order: { supplier_id: "" } }
    assert_redirected_to order_path(order)
    assert flash[:alert].present?
    assert_equal @supplier, order.reload.supplier
  end

  test "advance refuses a received order" do
    order = create_order(organization: @org, supplier: @supplier, status: "received", reference: "PO-1")
    sign_in @user

    patch advance_order_path(order)
    assert_redirected_to order_path(order)
    assert_match(/already received/i, flash[:alert])
  end

  test "receiving a line whose part has no zone names it instead of losing it" do
    homeless = create_part(organization: @org, category: @category, name: "Nowhere")
    order = create_order(organization: @org, supplier: @supplier, status: "shipped", reference: "PO-1")
    order.order_lines.create!(part: homeless, quantity: 4)
    sign_in @user

    patch advance_order_path(order)
    assert_equal "received", order.reload.status
    assert flash[:notice].present?
    assert_includes flash[:alert], homeless.reference
  end

  test "import_project, assign_storage and update refuse a closed order" do
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    order = create_order(organization: @org, supplier: @supplier, status: "cancelled", reference: "PO-1")
    sign_in @user

    post import_project_order_path(order), params: { project_id: project.id, mode: "full" }
    assert_match(/cancelled/i, flash[:alert])
    post assign_storage_order_path(order), params: { storage_location_id: @location.id }
    assert_match(/cancelled/i, flash[:alert])
    assert_no_difference -> { OrderLine.count } do
      patch order_path(order), params: { order: { notes: "changed" } }
    end
    assert_match(/cancelled/i, flash[:alert])
  end

  test "import_project with nothing to order says so" do
    project = create_project(organization: @org, reference: Project.next_reference(@org))
    project.project_lines.create!(part: nil, quantity: 2, match_type: "none", raw_reference: "UNKNOWN")
    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    sign_in @user

    assert_no_difference -> { OrderLine.count } do
      post import_project_order_path(order), params: { project_id: project.id, mode: "full" }
    end
    assert_match(/nothing to import/i, flash[:alert])
  end

  test "assign_storage refuses a zone of another organization" do
    order = create_order(organization: @org, supplier: @supplier, status: "pending", reference: "PO-1")
    order.order_lines.create!(part: @part, quantity: 5)
    foreign = create_storage_location(organization: create_user.organizations.first)
    sign_in @user

    post assign_storage_order_path(order), params: { storage_location_id: foreign.id }
    assert_match(/choose a storage zone/i, flash[:alert])
    assert order.order_lines.first.allocations.none?
  end

  test "push_to_cart needs a line with a Mouser part number, and reports Mouser's errors" do
    mouser, = Supplier.ensure_catalog_provider(@org, "mouser")
    order = create_order(organization: @org, supplier: mouser, status: "pending", reference: "PO-1")
    order.order_lines.create!(part: @part, quantity: 3)
    sign_in @user

    stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { FakeOrderClient.new }) do
      post push_to_cart_order_path(order)
    end
    assert_match(/no line has a mouser/i, flash[:alert])

    @part.part_suppliers.create!(supplier: mouser, supplier_sku: "603-RC0805")
    failing = FakeOrderClient.new
    failing.define_singleton_method(:create_cart) { |*, **| raise SupplierCatalog::LookupError, "Mouser is down" }
    stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { failing }) do
      post push_to_cart_order_path(order)
    end
    assert_equal "Mouser is down", flash[:alert]
  end

  test "push_to_cart without a total still builds the cart, with checkout link and skipped lines" do
    mouser, = Supplier.ensure_catalog_provider(@org, "mouser")
    @part.part_suppliers.create!(supplier: mouser, supplier_sku: "603-RC0805")
    order = create_order(organization: @org, supplier: mouser, status: "pending", reference: "PO-1")
    order.order_lines.create!(part: @part, quantity: 3)
    order.order_lines.create!(part: create_part(organization: @org, category: @category, name: "No SKU"), quantity: 1)
    sign_in @user

    cart = SupplierCatalog::CartResult.new(cart_key: "abc", merchandise_total: nil, currency: "EUR", lines: [], checkout_url: "https://www.mouser.com/cart")
    stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { FakeOrderClient.new(cart: cart) }) do
      post push_to_cart_order_path(order)
    end
    assert_match(/built a mouser cart/i, flash[:notice])
    assert_includes flash[:notice], "https://www.mouser.com/cart"
    assert_match(/1 line/i, flash[:notice])
  end

  test "import_supplier_order needs a key, a number and lines" do
    sign_in @user
    post import_supplier_order_orders_path, params: { order_number: "9988" }
    assert_match(/order api key/i, flash[:alert])

    @org.update!(mouser_order_api_key: "order-key")
    empty = SupplierCatalog::OrderResult.new(order_number: "9988", status: "Shipped", placed_at: nil, total: nil, currency: "EUR", lines: [])
    stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { FakeOrderClient.new(order: empty) }) do
      post import_supplier_order_orders_path, params: { order_number: " " }
      assert_match(/enter an order number/i, flash[:alert])

      assert_no_difference -> { Order.count } do
        post import_supplier_order_orders_path, params: { order_number: "9988" }
      end
      assert_match(/no importable lines/i, flash[:alert])
    end
  end

  test "import_supplier_order reports a line that can't be saved" do
    @org.update!(mouser_order_api_key: "order-key")
    sign_in @user
    result = SupplierCatalog::OrderResult.new(
      order_number: "9988", status: "Shipped", placed_at: "2026-07-01", total: "5.0", currency: "EUR",
      lines: [ SupplierCatalog::OrderLineResult.new(mpn: "NEW-IC-1", manufacturer: "ACME", supplier_sku: "603-new", description: "New op-amp", quantity: 2, unit_price: "-1") ]
    )

    assert_no_difference -> { Order.count } do
      stub_singleton(SupplierCatalog, :mouser_order_client, ->(_org) { FakeOrderClient.new(order: result) }) do
        post import_supplier_order_orders_path, params: { order_number: "9988" }
      end
    end
    assert_redirected_to orders_path
    assert flash[:alert].present?
  end

  class FakeOrderClient
    def initialize(cart: nil, order: nil)
      @cart = cart
      @order = order
    end

    def create_cart(_items, currency: nil)
      @cart
    end

    def import_order(_number)
      @order
    end
  end

  def stock(part, quantity)
    StockMovement.create!(organization: @org, part: part, storage_location: @location,
      movement_type: "in", quantity_delta: quantity)
  end
end
