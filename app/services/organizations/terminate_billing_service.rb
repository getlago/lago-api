# frozen_string_literal: true

module Organizations
  # Ends everything that bills for an organization pending deletion: its subscriptions, billed now so their final
  # invoices are issued, its contracts, then its wallets, whose recurring top-ups would bill again. Each record is
  # terminated through its own service, and a failure does not stop the others: the run fails with the first error
  # once all were tried, and a rerun only finds what is still live.
  class TerminateBillingService < BaseService
    Result = BaseResult

    # An incomplete subscription first: an active one whose next subscription is incomplete cannot be terminated.
    SUBSCRIPTION_STATUSES = %i[incomplete active pending].freeze

    def initialize(organization:)
      @organization = organization
      @failures = []
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization

      SUBSCRIPTION_STATUSES.each do |status|
        organization.subscriptions.where(status:).find_each do |subscription|
          track(Subscriptions::TerminateService.call(subscription:, async: false))
        end
      end
      organization.contracts.live.find_each { track(Contracts::TerminateService.call(contract: it)) }
      organization.wallets.active.find_each { track(Wallets::TerminateService.call(wallet: it)) }

      if failures.any?
        result.fail_with_error!(failures.first)
      else
        result
      end
    end

    private

    attr_reader :organization, :failures

    def track(record_result)
      failures << record_result.error if record_result.failure?
    end
  end
end
