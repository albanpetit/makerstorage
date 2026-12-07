require "test_helper"

# "Fetch from supplier": PartsController#refresh_from_catalog (part sheet) and
# #bulk_refresh_from_catalog (inventory bulk bar), plus PartCatalogRefreshJob.
class PartCatalogRefreshControllerTest < ActionDispatch::IntegrationTest
  class FakeProvider
    PROVIDER = "mouser"

    def initialize(results) = @results = results
    def search(_query) = @results
  end

  setup do
    @user = create_user
    @org = @user.organizations.first
    @org.update!(mouser_api_key: "search-key")
    @part = create_part(organization: @org, name: "BC547B", mpn: "BC547B", category: create_category(organization: @org))
    @match = SupplierCatalog::PartResult.new(
      name: "NPN transistor", mpn: "BC547B", manufacturer: "onsemi", package_type: "TO-92",
      supplier_sku: "512-BC547B", provider: "mouser"
    )
    sign_in @user
  end

  def with_catalog(results, &block)
    stub_singleton(SupplierCatalog, :providers_for, ->(_org) { [ FakeProvider.new(results) ] }, &block)
  end

  test "refresh_from_catalog fills the part and says where from" do
    with_catalog([ @match ]) { post refresh_from_catalog_part_path(@part), as: :json }

    assert_response :success
    assert_equal "updated", response.parsed_body["status"]
    assert_includes response.parsed_body["message"], "Mouser Electronics"
    assert_equal "onsemi", @part.reload.manufacturer
    assert_equal "NPN transistor", @part.name
  end

  test "refresh_from_catalog reports a part no catalog has" do
    with_catalog([]) { post refresh_from_catalog_part_path(@part), as: :json }

    assert_equal "not_found", response.parsed_body["status"]
    assert_nil @part.reload.manufacturer
  end

  test "refresh_from_catalog answers a catalog error and a missing catalog" do
    failing = Object.new
    def failing.search(_) = raise(SupplierCatalog::LookupError, "Mouser is down")
    failing.singleton_class.const_set(:PROVIDER, "mouser")

    stub_singleton(SupplierCatalog, :providers_for, ->(_org) { [ failing ] }) { post refresh_from_catalog_part_path(@part), as: :json }
    assert_response :bad_gateway
    assert_equal "Mouser is down", response.parsed_body["error"]

    stub_singleton(SupplierCatalog, :providers_for, ->(_org) { [] }) { post refresh_from_catalog_part_path(@part), as: :json }
    assert_response :unprocessable_entity
  end

  test "refresh_from_catalog is refused to a viewer and can't reach another organization's part" do
    viewer = create_user
    OrganizationMembership.create!(organization: @org, user: viewer, role: "viewer")
    sign_in viewer
    with_catalog([ @match ]) { post refresh_from_catalog_part_path(@part), as: :json }
    assert_nil @part.reload.manufacturer

    sign_in @user
    foreign = create_part(organization: create_organization, mpn: "BC547B")
    with_catalog([ @match ]) { post refresh_from_catalog_part_path(foreign), as: :json }
    assert_response :not_found
  end

  test "bulk_refresh_from_catalog queues the organization's selected parts" do
    foreign = create_part(organization: create_organization)

    assert_enqueued_with(job: PartCatalogRefreshJob, args: [ @org, [ @part.id ], @user ]) do
      post bulk_refresh_from_catalog_parts_path, params: { part_ids: [ @part.id, foreign.id ] }
    end
    assert_redirected_to parts_path
  end

  test "bulk_refresh_from_catalog needs a catalog" do
    @org.update!(mouser_api_key: nil)

    assert_no_enqueued_jobs only: PartCatalogRefreshJob do
      post bulk_refresh_from_catalog_parts_path, params: { part_ids: [ @part.id ] }
    end
  end

  test "the job fills each part and logs one summary event" do
    other = create_part(organization: @org, name: "nothing", mpn: "UNKNOWN-1")

    assert_difference -> { ActivityEvent.count } => 1 do
      with_catalog([ @match ]) { PartCatalogRefreshJob.perform_now(@org, [ @part.id, other.id ], @user) }
    end

    assert_equal "onsemi", @part.reload.manufacturer
    assert_nil other.reload.manufacturer
    assert_equal 1, ActivityEvent.last.details["updated"]
  end
end
