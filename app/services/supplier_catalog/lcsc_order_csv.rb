# frozen_string_literal: true

module SupplierCatalog
  # Reads the CSV LCSC lets you download from an order (and from the cart):
  #   LCSC Part Number, Manufacture Part Number, Manufacturer, Customer NO.,
  #   Package, Description, RoHS, Order Qty., Min\Mult Order Qty.,
  #   Unit Price($), Order Price($)
  # into OrderLineResults, matched by header name (LCSC has moved and renamed
  # columns over time). LCSC has no order API for us (partner-only), so a file
  # is the way in. Prices are USD: kept only for USD organizations, like the
  # LCSC catalog lookup.
  module LcscOrderCsv
    class FormatError < StandardError; end

    module_function

    def parse(path, currency:)
      lines = []
      BomParser.each_row(path) do |row|
        sku = cell(row, :lcsc_part_number, :lcsc, :lcsc_part)
        quantity = Quantity.parse(cell(row, :order_qty, :quantity, :qty))
        next if sku.blank? || !sku.match?(/\AC\d+\z/i) || quantity.nil? || !quantity.positive?

        lines << OrderLineResult.new(
          supplier_sku: sku.upcase,
          mpn: cell(row, :manufacture_part_number, :manufacturer_part_number, :mpn),
          manufacturer: cell(row, :manufacturer),
          description: cell(row, :description).presence || cell(row, :manufacture_part_number),
          quantity: quantity,
          unit_price: currency.to_s.casecmp?("USD") ? cell(row, :unit_price, :unit_price_usd).to_s.delete("$").presence : nil
        )
      end
      raise FormatError, I18n.t("errors.lcsc.order_csv_unreadable") if lines.empty?

      lines
    rescue CSV::MalformedCSVError
      raise FormatError, I18n.t("errors.lcsc.order_csv_unreadable")
    end

    def cell(row, *keys)
      keys.each do |key|
        value = row[key].to_s.strip
        return value if value.present?
      end
      nil
    end
  end
end
