# frozen_string_literal: true

module Sources
  # Batches the customer counts of the taxes of one organization into a fixed number of grouped queries.
  #
  # Usage in GraphQL types:
  #   dataloader.with(Sources::TaxCustomersCount, object.organization_id).load(object.id)
  class TaxCustomersCount < GraphQL::Dataloader::Source
    def initialize(organization_id)
      @organization_id = organization_id
    end

    def fetch(tax_ids)
      counts = Tax.customers_counts(organization_id: @organization_id, tax_ids:)
      tax_ids.map { counts.fetch(it, 0) }
    end
  end
end
