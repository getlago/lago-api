# frozen_string_literal: true

module BillingOperations
  module Schedule
    # Fills obligations due through the timestamp under the caller's billing-schedule lock.
    class DueOperationsService < BaseService
      Result = BaseResult[:billing_operations]

      def initialize(contract_rate_card:, schedule:, timestamp:, previous_operation:, units_history: nil)
        @contract_rate_card = contract_rate_card
        @units_history = units_history
        @schedule = schedule
        @timestamp = timestamp
        @previous_operation = previous_operation
        super
      end

      def call
        result.billing_operations = []
        return result.not_found_failure!(resource: "contract_rate_card") unless contract_rate_card
        return result unless schedule && action_type

        # Restarting at the card's effective date would bill earlier periods again.
        from = previous_operation ? previous_operation.coverage_ended_at : contract_rate_card.effective_date_in_billing_timezone
        return result.single_validation_failure!(field: :operation, error_code: "missing_saved_units") unless from

        result.billing_operations = ApplicationRecord.transaction(requires_new: true) { create_due_operations(from) }
        result
      rescue ActiveRecord::RecordInvalid => error
        result.record_validation_failure!(record: error.record)
      rescue BaseService::FailedResult => error
        result.fail_with_error!(error)
      end

      private

      attr_reader :contract_rate_card, :schedule, :timestamp, :previous_operation

      def action_type
        @action_type ||= contract_rate_card.periodic_billing_action
      end

      def units_history(from)
        @units_history ||= ContractRateCardUnitsHistoryQuery.call!(organization: contract_rate_card.organization,
          contract_rate_cards: [contract_rate_card], from:, billing_only: true).histories.fetch(contract_rate_card.id)
      end

      def create_due_operations(from)
        schedule.obligations_due_by(timestamp, from:, after: previous_operation&.billing_at).map do |obligation, billing_at|
          BillingOperations::CreateService.call!(
            contract_rate_card:, action_type:, reason: "periodic_continuation", units_history: units_history(from),
            planned_operation: PlannedOperation.new(obligation:, billing_at:)
          ).operation
        end
      end
    end
  end
end
