# frozen_string_literal: true

module Clock
  class SubscriptionsBillerJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 4.hours

    def perform
      # A deactivated organization skips its billing days: they are not billed after reactivation either.
      Organization.where.not(id: Organization.billing_paused.select(:id)).find_each do |organization|
        Subscriptions::OrganizationBillingJob.perform_later(organization:)
      end
    end
  end
end
