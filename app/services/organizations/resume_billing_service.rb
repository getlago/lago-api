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
      return result if billing_pause.caught_up_at || organization.billing_paused?

      end_subscriptions
      end_contracts
      postpone_contract_starts
      skip_contract_billing

      first_failure = failures.first
      if first_failure.nil?
        billing_pause.update!(caught_up_at: Time.current)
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

    # The clock only ends a subscription on its end date. Its final invoice fell in the pause, but the days the customer
    # paid in advance after the end are still credited. One that never started is canceled.
    def end_subscriptions
      TerminateBillingService::SUBSCRIPTION_STATUSES.each do |status|
        organization.subscriptions.where(status:, ending_at: pause_window).find_each do |subscription|
          attempt do
            Subscriptions::TerminateService.call(
              subscription:, terminated_at: subscription.ending_at, on_termination_invoice: :skip
            )
          end
        end
      end
    end

    # The final operations of a contract are saved here, then skipped with the other ones of the pause.
    def end_contracts
      organization.contracts.where(status: %i[active pending], ended_at: pause_window).find_each do |contract|
        attempt { Contracts::TerminateService.call(contract:, timestamp: contract.ended_at) }
      end
    end

    def postpone_contract_starts
      organization.contracts.pending.where(started_at: pause_window).find_each do |contract|
        attempt { Contracts::PostponeStartService.call(contract:, started_at: billing_pause.ended_at) }
      end
    end

    def skip_contract_billing
      organization.customers.where(id: customer_ids_with_due_contracts).find_each do |customer|
        attempt do
          BillingOperations::SkipPausedService.call(
            customer:, paused_from: billing_pause.started_at, paused_until: billing_pause.ended_at
          )
        end
      end
    end

    def customer_ids_with_due_contracts
      timestamp = billing_pause.ended_at
      due_cards = ContractRateCard.due_for_billing(timestamp).where(organization_id: organization.id)
      due_terms = ContractRateCardTerm.due_for_reconciliation(timestamp).where(organization_id: organization.id)
      due_operations = Customer.with_due_billing_operations(timestamp).where(organization_id: organization.id)

      due_cards.distinct.pluck("contracts.customer_id") | due_terms.distinct.pluck("contracts.customer_id") | due_operations.ids
    end

    def pause_window
      billing_pause.started_at..billing_pause.ended_at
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
