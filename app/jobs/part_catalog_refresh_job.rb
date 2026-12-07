class PartCatalogRefreshJob < ApplicationJob
  queue_as :default

  # Fills parts from the organization's supplier catalogs (PartCatalogRefresh),
  # one lookup per part: the inventory's bulk "Fetch from supplier", and the
  # parts an order import created. The changes are logged as one summary event
  # under +user+ (nil = not logged, like any job). A part that fails is skipped;
  # parts deleted meanwhile are gone from the query.
  def perform(organization, part_ids, user = nil)
    providers = SupplierCatalog.providers_for(organization)
    return if providers.empty?

    updated = 0
    ActivityEvent.without_recording do
      organization.parts.where(id: part_ids).find_each do |part|
        result = PartCatalogRefresh.new(part, providers: providers).call
        updated += 1 if result.updated?
      rescue SupplierCatalog::Error, ActiveRecord::RecordInvalid => e
        Rails.logger.info("[PartCatalogRefreshJob] part #{part.id}: #{e.message}")
      end
    end

    return unless user && updated.positive?

    Current.set(user: user) do
      ActivityEvent.record!(organization, "update", details: { "updated" => updated, "source" => "supplier catalog" })
    end
  end
end
