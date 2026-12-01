# frozen_string_literal: true

module Clock
  class SubscriptionsBillerJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 4.hours

    def perform
      Organization.find_each do |organization|
        Subscriptions::OrganizationBillingJob.perform_after_commit(organization:)
      end
    end
  end
end
