# frozen_string_literal: true

# Fills a saved part from the organization's supplier catalogs (Mouser, DigiKey,
# LCSC): "Fetch from supplier" on the part sheet, the inventory bulk bar, and
# the parts an order import creates.
#
# The part is looked up by what identifies it exactly: its supplier part number
# at each catalog it's linked to, else its MPN. A result is only used when its
# MPN or supplier part number is the one searched, so a keyword hit on a
# neighbouring part never overwrites anything.
#
# What it changes:
# - blank details (MPN, manufacturer, description, value, package, ratings,
#   RoHS, unit price, footprint when one of the org's footprints has the
#   package's name) are filled; typed values are kept;
# - the name is replaced only when it's a placeholder (blank, the MPN, or the
#   supplier part number), as order imports leave it;
# - the supplier link of that catalog is created or refreshed (part number if
#   blank, price, price breaks, product page);
# - the image is hotlinked and the datasheet downloaded (in a job) when the
#   part has none.
class PartCatalogRefresh
  Result = Struct.new(:status, :provider, :fields, keyword_init: true) do
    def updated? = status == :updated
  end

  FILLED_FIELDS = %i[mpn manufacturer description value package_type tolerance voltage_rating power_rating].freeze

  def initialize(part, providers: nil)
    @part = part
    @organization = part.organization
    @providers = providers || SupplierCatalog.providers_for(@organization)
  end

  # Returns a Result: :updated (with the provider and the fields it changed),
  # :unchanged (found, nothing new), :not_found, or :no_reference (nothing to
  # search by). Raises SupplierCatalog::NotConfiguredError when no catalog is
  # set up, and LookupError when every search failed.
  def call
    raise SupplierCatalog::NotConfiguredError, I18n.t("errors.supplier_catalog.not_configured") if @providers.empty?

    searches = planned_searches
    return Result.new(status: :no_reference, fields: []) if searches.empty?

    match, errors = find_match(searches)
    raise errors.first if match.nil? && errors.any? && errors.size == searches.size
    return Result.new(status: :not_found, fields: []) unless match

    fields = apply(match)
    Result.new(status: fields.any? ? :updated : :unchanged, provider: match.provider, fields: fields)
  end

  private

  # [provider, query, kind] pairs, most exact first: the part's own supplier
  # part number at each linked catalog, then its MPN at every catalog.
  def planned_searches
    links = @part.part_suppliers.includes(:supplier).to_a
    by_sku = @providers.filter_map do |provider|
      link = links.find { |l| l.supplier&.catalog_provider == provider_name(provider) && l.supplier_sku.present? }
      [ provider, link.supplier_sku.strip, :sku ] if link
    end
    by_mpn = @part.mpn.present? ? @providers.map { |provider| [ provider, @part.mpn.strip, :mpn ] } : []
    by_sku + by_mpn
  end

  def find_match(searches)
    errors = []
    searches.each do |provider, query, kind|
      results = provider.search(query)
      match = results.find { |result| exact?(result, query, kind) }
      return [ match, errors ] if match
    rescue SupplierCatalog::LookupError => e
      errors << e
    end
    [ nil, errors ]
  end

  def exact?(result, query, kind)
    value = kind == :sku ? result.supplier_sku : result.mpn
    normalize(value) == normalize(query)
  end

  def normalize(text)
    text.to_s.downcase.gsub(/[^a-z0-9]/, "")
  end

  def provider_name(provider)
    provider.class::PROVIDER
  end

  def apply(result)
    changed = []
    Part.transaction do
      placeholder_names = [ @part.mpn, *@part.part_suppliers.map(&:supplier_sku) ].compact.map { |text| normalize(text) }
      if result.name.present? && (@part.name.blank? || placeholder_names.include?(normalize(@part.name)))
        @part.name = result.name.to_s.first(255)
      end

      FILLED_FIELDS.each do |field|
        new_value = result.public_send(field)
        @part.public_send(:"#{field}=", new_value.to_s.strip) if @part.public_send(field).blank? && new_value.present?
      end
      @part.rohs_compliant = true if result.rohs_compliant && !@part.rohs_compliant
      @part.unit_price = result.unit_price if (@part.unit_price.nil? || @part.unit_price.zero?) && result.unit_price.present?
      @part.footprint ||= matching_footprint(@part.package_type)

      image = Part.supplier_image_url(result.image_url)
      @part.image_source_url = image if image && @part.image_source_url.blank? && !@part.images.attached?

      changed = @part.changed.map(&:to_sym)
      @part.save!

      changed << :supplier_link if refresh_supplier_link(result)
    end

    if result.datasheet_url.present? && !@part.datasheet.attached?
      AttachRemotePartAssetsJob.perform_later(@part, datasheet_url: result.datasheet_url)
      changed << :datasheet
    end
    changed
  end

  def matching_footprint(package)
    return nil if package.blank?

    @organization.footprints.find_by("LOWER(name) = ?", package.strip.downcase)
  end

  def refresh_supplier_link(result)
    supplier, = Supplier.ensure_catalog_provider(@organization, result.provider)
    link = @part.part_suppliers.find_or_initialize_by(supplier: supplier)
    link.supplier_sku = result.supplier_sku if link.supplier_sku.blank? && result.supplier_sku.present?
    link.unit_price = result.unit_price if result.unit_price.present?
    link.price_breaks = result.price_breaks if result.price_breaks.present?
    link.url = result.product_url if result.product_url.present?
    link.valid? # normalizes the price breaks, so unchanged ones don't read as a change
    return false unless link.new_record? || link.changed?

    link.save!
    true
  end
end
