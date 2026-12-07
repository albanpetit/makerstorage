require "test_helper"

class PartCatalogRefreshTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  # A catalog provider answering canned results, recording what it was asked.
  class FakeProvider
    PROVIDER = "mouser"
    attr_reader :queries

    def initialize(results = [], error: nil)
      @results = results
      @error = error
      @queries = []
    end

    def search(query)
      @queries << query
      raise @error if @error

      @results
    end
  end

  setup do
    @org = create_organization
    @part = create_part(organization: @org, name: "LM358DR", mpn: "LM358DR", category: create_category(organization: @org))
  end

  def result(**attrs)
    SupplierCatalog::PartResult.new(
      name: "Dual op-amp", mpn: "LM358DR", manufacturer: "Texas Instruments", description: "Op Amp Dual GP 32V",
      package_type: "SOIC-8", unit_price: "0.42", price_breaks: [ { quantity: 10, unit_price: "0.30" } ],
      rohs_compliant: true, datasheet_url: "https://www.ti.com/lit/ds/lm358.pdf",
      image_url: "https://www.mouser.com/images/ti/images/lm358.jpg", product_url: "https://www.mouser.fr/ProductDetail/595-LM358DR",
      supplier_sku: "595-LM358DR", provider: "mouser", **attrs
    )
  end

  test "fills blank details, the placeholder name, the supplier link, the image and the datasheet" do
    footprint = create_footprint(organization: @org, name: "soic-8")
    provider = FakeProvider.new([ result ])

    outcome = nil
    assert_enqueued_with(job: AttachRemotePartAssetsJob) do
      outcome = PartCatalogRefresh.new(@part, providers: [ provider ]).call
    end

    assert outcome.updated?
    assert_equal "mouser", outcome.provider
    @part.reload
    assert_equal "Dual op-amp", @part.name
    assert_equal "Texas Instruments", @part.manufacturer
    assert_equal "SOIC-8", @part.package_type
    assert_equal footprint, @part.footprint
    assert @part.rohs_compliant
    assert_equal BigDecimal("0.42"), @part.unit_price
    assert_equal "https://www.mouser.com/images/ti/images/lm358.jpg", @part.image_source_url

    link = @part.part_suppliers.sole
    assert_equal "mouser", link.supplier.catalog_provider
    assert_equal "595-LM358DR", link.supplier_sku
    assert_equal "https://www.mouser.fr/ProductDetail/595-LM358DR", link.url
    assert_equal 1, link.price_breaks.size
  end

  test "keeps what was typed and a real name" do
    @part.update!(name: "Op-amp for the preamp", manufacturer: "ST", package_type: "DIP-8")

    PartCatalogRefresh.new(@part, providers: [ FakeProvider.new([ result ]) ]).call

    @part.reload
    assert_equal "Op-amp for the preamp", @part.name
    assert_equal "ST", @part.manufacturer
    assert_equal "DIP-8", @part.package_type
    assert_equal "Op Amp Dual GP 32V", @part.description
  end

  test "searches the part's supplier part number first and ignores results that aren't an exact match" do
    supplier, = Supplier.ensure_catalog_provider(@org, "mouser")
    @part.part_suppliers.create!(supplier: supplier, supplier_sku: "595-LM358DR")
    provider = FakeProvider.new([ result(mpn: "LM358DRG4", supplier_sku: "595-LM358DRG4") ])

    outcome = PartCatalogRefresh.new(@part, providers: [ provider ]).call

    assert_equal :not_found, outcome.status
    assert_equal [ "595-LM358DR", "LM358DR" ], provider.queries
    assert_nil @part.reload.manufacturer
  end

  test "has nothing to search without an MPN or a supplier part number" do
    @part.update!(mpn: nil)
    provider = FakeProvider.new([ result ])

    assert_equal :no_reference, PartCatalogRefresh.new(@part, providers: [ provider ]).call.status
    assert_empty provider.queries
  end

  test "is unchanged when the part already has everything" do
    PartCatalogRefresh.new(@part, providers: [ FakeProvider.new([ result ]) ]).call
    @part.reload.datasheet.attach(io: StringIO.new("%PDF-1.4"), filename: "ds.pdf", content_type: "application/pdf")

    assert_equal :unchanged, PartCatalogRefresh.new(@part.reload, providers: [ FakeProvider.new([ result ]) ]).call.status
  end

  test "raises the lookup error when every search failed, and needs a catalog" do
    failing = FakeProvider.new(error: SupplierCatalog::LookupError.new("Mouser refused the key"))

    assert_raises(SupplierCatalog::LookupError) { PartCatalogRefresh.new(@part, providers: [ failing ]).call }
    assert_raises(SupplierCatalog::NotConfiguredError) { PartCatalogRefresh.new(@part, providers: []).call }
  end
end
