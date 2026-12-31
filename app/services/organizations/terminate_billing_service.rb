# frozen_string_literal: true

module Organizations
  # Ends everything that bills for an organization pending deletion: its subscriptions, billed now so their final
  # invoices are issued (no invoice nor credit note when a deactivation paused its billing), its contracts, then its
  # wallets, whose recurring top-ups would bill again. Each record is terminated through its own service, and a failure,
  # failed result or exception, does not stop the others: the run fails or raises with the first error once all were
  # tried, and a rerun only finds what is still live.
  class TerminateBillingService < BaseService
    Result = BaseResult

    # An incomplete subscription first: an active one whose next subscription is incomplete cannot be terminated.
    SUBSCRIPTION_STATUSES = %i[incomplete active pending].freeze

    # Everything `call` ends, of any organization: what is left in it still has to be terminated.
    def self.live_billing
      [Subscription.where(status: SUBSCRIPTION_STATUSES), Contract.live, Wallet.active]
    end

    def initialize(organization:)
      @organization = organization
      @failures = []
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization

      SUBSCRIPTION_STATUSES.each do |status|
        organization.subscriptions.where(status:).find_each do |subscription|
          attempt { Subscriptions::TerminateService.call(subscription:, async: false, **termination_options) }
        end
      end
      organization.contracts.live.find_each { |contract| attempt { Contracts::TerminateService.call(contract:) } }
      organization.wallets.active.find_each { |wallet| attempt { Wallets::TerminateService.call(wallet:) } }

      first_failure = failures.first
      if first_failure.nil?
        result
      elsif first_failure.is_a?(BaseService::FailedResult)
        result.fail_with_error!(first_failure)
      else
        raise first_failure
      end
    end

    private

    attr_reader :organization, :failures

    def termination_options
      organization.billing_paused? ? {on_termination_invoice: :skip, on_termination_credit_note: :skip} : {}
    end

    def attempt
      record_result = yield
      failures << record_result.error if record_result.failure?
    rescue => e
      # Any record can raise (a stale row, a provider call): the others are still terminated, and the job retries.
      failures << e
    end
  end
end
