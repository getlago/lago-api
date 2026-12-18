# frozen_string_literal: true

module Clock
  class FinalizeInvoicesJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      Invoice.ready_to_be_finalized.where.not(organization_id: purging_organization_ids).find_each do |invoice|
        Invoices::FinalizeJob.perform_later(invoice)
      end
    end

    private

    # Once a deletion's purge starts, ClickHouse no longer holds the events a draft would be refreshed from. The
    # sandbox of an organization goes with it.
    def purging_organization_ids
      production_ids = OrganizationDeletionRequest.purging.select(:organization_id)
      Organization.where(id: production_ids).or(Organization.where(production_organization_id: production_ids)).select(:id)
    end
  end
end
