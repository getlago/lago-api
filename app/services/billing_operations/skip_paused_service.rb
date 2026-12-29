# frozen_string_literal: true

module BillingOperations
  # Completes, with no invoice, the operations of a customer that fell due while its organization was deactivated. The
  # billing clock of a card is planned from its completed operations, so it moves to the first date after the pause.
  # What was already due before the pause is still billed.
  class SkipPausedService < BaseService
    Result = BaseResult[:billing_operations]

    def initialize(customer:, paused_from:, paused_until:)
      @customer = customer
      @paused_from = paused_from
      @paused_until = paused_until
      super
    end

    def call
      return result.not_found_failure!(resource: "customer") unless customer

      Customers::LockService.call!(customer:, scope: :billing_schedule) do
        # Saves the operations no clock saved during the pause.
        ScheduleService.call!(customer:, timestamp: paused_until)

        operations = skipped_operations.to_a
        operations.each { it.update!(processed_at: Time.current) }
        reset_billing_clocks(operations)
        delete_terminated_contract_snapshots(operations)
        result.billing_operations = operations
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :customer, :paused_from, :paused_until

    # Paid fees are only put on an invoice, which charges nothing: they keep their invoice.
    def skipped_operations
      customer.billing_operations.pending.processable
        .where(organization_id: customer.organization_id, billing_at: paused_from..paused_until)
        .where.not(action_type: "regroup_paid_fees")
        .includes(contract_rate_card: :contract)
        .order(:billing_at, :created_at, :id)
    end

    def reset_billing_clocks(operations)
      ContractRateCard.where(organization_id: customer.organization_id, id: operations.map(&:contract_rate_card_id))
        .preload(*ContractRateCard::BILLING_CLOCK_PRELOADS, :organization, contract: :customer)
        .find_each(batch_size: ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |contract_rate_card|
          ContractRateCards::ResetBillingClockService.call!(contract_rate_card:, timestamp: paused_until)
        end
    end

    # Billing the last operation of a terminated contract deletes them, and these are never billed.
    def delete_terminated_contract_snapshots(operations)
      operations.map { it.contract_rate_card.contract }.uniq.select(&:terminated?).each do |contract|
        RecurringAggregationSnapshots::DeleteTerminatedContractService.call!(contract:)
      end
    end
  end
end
