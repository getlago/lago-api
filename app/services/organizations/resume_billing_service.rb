# frozen_string_literal: true

module Organizations
  # Settles what fell due while an organization was deactivated, so billing restarts at the next billing date and the
  # pause is never billed. The billing clocks leave the organization out until every record is settled. Each record is
  # settled on its own, and a failure does not stop the others: a rerun only finds what is left.
  class ResumeBillingService < BaseService
    Result = BaseResult[:billing_pause]

    def initialize(billing_pause:)
      @billing_pause = billing_pause
      @failures = []
      super
    end

    def call
      return result.not_found_failure!(resource: "billing_pause") unless billing_pause

      result.billing_pause = billing_pause
      # Deactivated again before this ran: the next reactivation settles both pauses.
      return result if billing_pause.settled_at || organization.billing_paused?

      unsettled_pauses.each { settle(it) }
      bill_missed_dates if failures.empty?

      first_failure = failures.first
      if first_failure.nil?
        OrganizationBillingPause.where(id: unsettled_pauses.map(&:id)).update_all(settled_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
        billing_pause.reload
        result
      elsif first_failure.is_a?(BaseService::FailedResult)
        result.fail_with_error!(first_failure)
      else
        raise first_failure
      end
    end

    private

    attr_reader :billing_pause, :failures

    delegate :organization, to: :billing_pause

    def now
      @now ||= Time.current
    end

    # The pauses of an organization are settled together, oldest first: the clocks wait for all of them.
    def unsettled_pauses
      @unsettled_pauses ||= organization.billing_pauses.unsettled.order(:started_at).to_a
    end

    def settle(pause)
      # First, as the new plan can also have ended during the pause.
      apply_downgrades(pause)
      # The clock only ends a subscription on its end date. Its final invoice fell in the pause, but the days the
      # customer paid in advance after the end are still credited. One that never started is canceled.
      end_subscriptions(pause.started_at..pause.ended_at, on_termination_invoice: :skip)
      end_contracts(pause)
      postpone_contract_starts(pause)
      skip_contract_billing(pause)
    end

    # The subscription clocks only read the current day, so the dates that passed since the reactivation, while the
    # pause was not settled, are billed here. Contracts keep their due dates. It runs before the hold is lifted: if it
    # stops halfway, the next run finds what is left.
    def bill_missed_dates
      reactivated_at = unsettled_pauses.first.ended_at
      # Noon UTC falls on each local date exactly once, in every timezone.
      (reactivated_at.to_date..now.to_date).map { it.in_time_zone("UTC").change(hour: 12) }.each do |billing_at|
        next if billing_at >= now

        attempt { Subscriptions::OrganizationBillingService.call(organization:, billing_at:, settling_pause: true) }
      end

      end_subscriptions(reactivated_at..now)
    end

    def apply_downgrades(pause)
      organization.subscriptions.active.where(id: organization.subscriptions.pending.select(:previous_subscription_id))
        .find_each do |subscription|
          attempt do
            Subscriptions::SkipPausedDowngradeService.call(
              subscription:, paused_from: pause.started_at, paused_until: pause.ended_at
            )
          end
        end
    end

    def end_subscriptions(window, **options)
      TerminateBillingService::SUBSCRIPTION_STATUSES.each do |status|
        organization.subscriptions.where(status:, ending_at: window).find_each do |subscription|
          attempt { Subscriptions::TerminateService.call(subscription:, terminated_at: subscription.ending_at, **options) }
        end
      end
    end

    # The final operations of a contract are saved here, then skipped with the other ones of the pause.
    def end_contracts(pause)
      organization.contracts.where(status: %i[active pending], ended_at: ..pause.ended_at).find_each do |contract|
        attempt { Contracts::TerminateService.call(contract:, timestamp: contract.ended_at) }
      end
    end

    # A start that arrived just before the pause counts too: no clock activated the contract, so all of it is billed
    # from its start.
    def postpone_contract_starts(pause)
      organization.contracts.pending.where(started_at: ..pause.ended_at).find_each do |contract|
        attempt { Contracts::PostponeStartService.call(contract:, started_at: pause.ended_at) }
      end
    end

    def skip_contract_billing(pause)
      organization.customers.where(id: customer_ids_with_due_contracts(pause.ended_at)).find_each do |customer|
        attempt do
          BillingOperations::SkipPausedService.call(
            customer:, paused_from: pause.started_at, paused_until: pause.ended_at
          )
        end
      end
    end

    def customer_ids_with_due_contracts(timestamp)
      due_cards = ContractRateCard.due_for_billing(timestamp).where(organization_id: organization.id)
      due_terms = ContractRateCardTerm.due_for_reconciliation(timestamp).where(organization_id: organization.id)
      due_operations = Customer.with_due_billing_operations(timestamp).where(organization_id: organization.id)

      due_cards.distinct.pluck("contracts.customer_id") | due_terms.distinct.pluck("contracts.customer_id") | due_operations.ids
    end

    def attempt
      record_result = yield
      failures << record_result.error if record_result.failure?
    rescue => e
      # Any record can raise (a stale row, a lock): the others are still settled, and the clock runs this again.
      failures << e
    end
  end
end
