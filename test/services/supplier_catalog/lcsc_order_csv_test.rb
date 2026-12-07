require "test_helper"

class SupplierCatalog::LcscOrderCsvTest < ActiveSupport::TestCase
  test "reads an LCSC order file by its headers" do
    lines = SupplierCatalog::LcscOrderCsv.parse(file_fixture("lcsc_order.csv").to_s, currency: "USD")

    assert_equal %w[C701334 C25804], lines.map(&:supplier_sku)
    assert_equal [ 5, 100 ], lines.map(&:quantity)
    assert_equal "ESP32-S2-WROVER-I-N4R2", lines.first.mpn
    assert_equal "Espressif Systems", lines.first.manufacturer
    assert_equal "4.955700", lines.first.unit_price
  end

  test "keeps USD prices out of other currencies" do
    lines = SupplierCatalog::LcscOrderCsv.parse(file_fixture("lcsc_order.csv").to_s, currency: "EUR")

    assert lines.all? { |line| line.unit_price.nil? }
  end

  test "refuses a file that isn't an LCSC order" do
    file = Tempfile.new([ "bom", ".csv" ])
    file.write("Reference,Value\nR1,10k\n")
    file.close

    assert_raises(SupplierCatalog::LcscOrderCsv::FormatError) { SupplierCatalog::LcscOrderCsv.parse(file.path, currency: "USD") }
  end
end
