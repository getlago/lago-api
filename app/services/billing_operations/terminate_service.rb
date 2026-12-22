# frozen_string_literal: true

module BillingOperations
  # The caller holds the customer billing lock while future work is cancelled and final
  # termination obligations are persisted.
  class TerminateService < BaseService
    Result = BaseResult[:billing_operations]

    def initialize(contract:, timestamp:)
      @contract = contract
      @timestamp = timestamp
      @billing_operations = []
      super
    end

    def call
      contract.applied_rate_cards.with_discarded.includes(:organization, rate_card: {product: :billable_metric}, contract: :customer).find_in_batches do |cards|
        operations_to_cancel = operations_to_cancel(cards)
        units_changes = units_changes_to_replan(cards)
        final_operations = final_operations(cards)
        histories = ContractRateCardUnitsHistoryQuery.call!(organization: contract.organization,
          contract_rate_cards: cards.select { !it.discarded? && it.rate_card.product.fixed? && it.requires_termination_billing?(timestamp:) }).histories

        cards.each do |contract_rate_card|
          cancelled = operations_to_cancel.fetch(contract_rate_card.id, [])
          renewal_cancelled = cancel_pending_operations!(cancelled)
          next if contract_rate_card.discarded?

          if contract_rate_card.requires_termination_billing?(timestamp:)
            operation = schedule_final_operation(contract_rate_card, final_operations, histories[contract_rate_card.id])
            billing_operations << operation if operation
          end
          # The termination can end coverage early. Replanning from the billing history keeps
          # overdue work and clears a clock with nothing left to bill, such as a later renewal.
          clock = ContractRateCards::ResetBillingClockService.call!(contract_rate_card:, timestamp:)
          schedule_due_renewals(contract_rate_card, clock.schedule) if renewal_cancelled && clock.schedule

          if (changes = units_changes[contract_rate_card.id])
            replacements = ReplanUnitsChangesService.call!(changes:, schedule: clock.schedule, timestamp:)
            billing_operations.concat(replacements.billing_operations)
          end
        end
      end
      result.billing_operations = billing_operations
      result
    rescue ActiveRecord::RecordInvalid => error
      result.record_validation_failure!(record: error.record)
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :contract, :timestamp, :billing_operations

    def operations_to_cancel(cards)
      cards.partition(&:discarded?).flat_map do |group|
        next [] if group.empty?

        BillingOperation.where(organization_id: contract.organization_id, contract_rate_card_id: group.map(&:id))
          .to_cancel_on_termination(timestamp:, effective_end:, include_renewals: !group.first.discarded?)
          .order(:id).to_a
      end.group_by(&:contract_rate_card_id)
    end

    def cancel_pending_operations!(operations)
      due_renewal_cancelled = false
      operations.each do |operation|
        operation.update!(
          cancelled_at: timestamp,
          cancellation_reason: BillingOperation::CANCELLATION_REASONS.fetch(:contract_termination)
        )
        due_renewal_cancelled ||= operation.billing_at <= timestamp
      end
      due_renewal_cancelled
    end

    def units_changes_to_replan(cards)
      advance_cards = cards.select { !it.discarded? && it.needs_reconciliation? }
      BillingOperation.units_changes.due_for_processing(timestamp)
        .where(organization_id: contract.organization_id, contract_rate_card_id: advance_cards.map(&:id))
        .where("coverage_ended_at > ?", effective_end)
        .select(:id, :organization_id, :contract_rate_card_id).group_by(&:contract_rate_card_id)
    end

    def schedule_due_renewals(contract_rate_card, schedule)
      history = BillingOperation.latest_periodic_by_card([contract_rate_card], organization_id: contract.organization_id, through: timestamp)
      due = Schedule::DueOperationsService.call!(contract_rate_card:, schedule:, timestamp:, previous_operation: history[contract_rate_card.id])
      billing_operations.concat(due.billing_operations)
    end

    def schedule_final_operation(contract_rate_card, final_operations, units_history)
      build = Billing::RateCards::BuildScheduleService.call(contract_rate_card:)
      return unless build.success?

      schedule = build.schedule
      planning_timestamp = BillingSegment.inclusive_end(effective_end)
      planned_operation = BillingOperations::Schedule::BuildPlannedOperation.call!(
        schedule:, at: planning_timestamp
      ).planned_operation
      return unless planned_operation

      planned_operation = planned_operation.with(billing_at: timestamp)
      action_type = contract_rate_card.periodic_billing_action
      return if final_operations.include?([contract_rate_card.id, action_type, planned_operation.cycle_started_at])

      BillingOperations::CreateService.call!(
        contract_rate_card:,
        action_type:,
        reason: BillingOperation::REASONS.fetch(:contract_termination),
        planned_operation:, units_history:
      ).operation
    end

    def effective_end
      [contract.billing_ends_at, timestamp].compact.min
    end

    # A retried termination finds the final operations its first run saved.
    def final_operations(cards)
      BillingOperation.where(
        organization_id: contract.organization_id,
        contract_rate_card_id: cards.map(&:id),
        reason: BillingOperation::REASONS.fetch(:contract_termination),
        billing_at: timestamp,
        cancelled_at: nil
      ).pluck(:contract_rate_card_id, :action_type, :target_cycle_started_at).to_set
    end
  end
end
