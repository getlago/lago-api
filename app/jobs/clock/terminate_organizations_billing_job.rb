# frozen_string_literal: true

module Clock
  # Terminates again what still bills for an organization pending deletion: a record created in a race with the request,
  # or a termination whose job was never enqueued.
  class TerminateOrganizationsBillingJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      organizations_with_live_billing.find_each do |organization|
        Organizations::TerminateBillingJob.perform_later(organization)
      end
    end

    private

    def organizations_with_live_billing
      organizations = Organization.pending_deletion

      Organizations::TerminateBillingService.live_billing
        .map { organizations.where(owned_by_organization(it)) }
        .reduce(:or)
    end

    def owned_by_organization(relation)
      relation.where("#{relation.table_name}.organization_id = organizations.id").arel.exists
    end
  end
end
