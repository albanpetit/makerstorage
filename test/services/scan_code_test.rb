require "test_helper"

class ScanCodeTest < ActiveSupport::TestCase
  setup do
    @org = create_organization
    @lookup = ScanCode.new(@org)
  end

  test "normalize keeps the code of a scanned label link and leaves other text alone" do
    assert_equal "MS-00042", ScanCode.normalize(" https://lab.example/scan?code=MS-00042 ")
    assert_equal "https://example.com/datasheet", ScanCode.normalize("https://example.com/datasheet")
    assert_equal "R-10K", ScanCode.normalize("R-10K")
  end

  test "part matches the IPN first, then barcode, SKU or MPN, and the part: fallback" do
    by_mpn = create_part(organization: @org, mpn: "ABC")
    by_ipn = create_part(organization: @org, ipn: "abc")

    assert_equal by_ipn, @lookup.part("ABC")
    assert_equal by_mpn, @lookup.part("part:#{by_mpn.id}")
    assert_nil @lookup.part("part:#{create_part(organization: create_organization).id}")
  end

  test "part matches a supplier's part number, and lists every part sharing an exact code" do
    supplier = create_supplier(organization: @org, name: "DigiKey")
    linked = create_part(organization: @org, mpn: "NE555P")
    PartSupplier.create!(part: linked, supplier: supplier, supplier_sku: "296-1411-5-ND")
    twin = create_part(organization: @org, mpn: "NE555P-ALT", sku: "ne555p")
    foreign = create_part(organization: create_organization, mpn: "NE555P")

    assert_equal linked, @lookup.part("296-1411-5-nd")
    assert_equal [ linked, twin ], @lookup.parts_matching("NE555P")
    assert_not_includes @lookup.parts_matching("NE555P"), foreign
    assert_equal [ linked ], @lookup.parts_matching("part:#{linked.id}")
  end

  test "search finds parts by part of an MPN, IPN, SKU, supplier part number or name, prefixes first" do
    supplier = create_supplier(organization: @org, name: "Mouser")
    stm = create_part(organization: @org, name: "MCU", mpn: "STM32F103C8T6")
    other = create_part(organization: @org, name: "Board with STM32F103", mpn: "BLUEPILL")
    by_sku = create_part(organization: @org, name: "Diode")
    PartSupplier.create!(part: by_sku, supplier: supplier, supplier_sku: "511-1N4148")
    create_part(organization: create_organization, mpn: "STM32F103RBT6")

    assert_equal [ [ stm, other ], false ], @lookup.search("stm32f103")
    assert_equal [ [ by_sku ], false ], @lookup.search("1n4148")
    assert_equal [ [ stm ], true ], @lookup.search("STM32", limit: 1)
    assert_equal [ [], false ], @lookup.search("s")
  end

  test "search takes LIKE wildcards literally" do
    create_part(organization: @org, mpn: "ABC")

    assert_equal [ [], false ], @lookup.search("A%")
    assert_equal [ [], false ], @lookup.search("A_C")
  end

  test "location matches the zone code or the zone: fallback within the organization" do
    zone = create_storage_location(organization: @org, code: "T1")
    foreign = create_storage_location(organization: create_organization, code: "T2")

    assert_equal zone, @lookup.location("t1")
    assert_equal zone, @lookup.location("zone:#{zone.id}")
    assert_nil @lookup.location("T2")
    assert_nil @lookup.location("zone:#{foreign.id}")
  end
end
