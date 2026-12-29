# frozen_string_literal: true

module BillingOperations
  class CreateService < BaseService
    Result = BaseResult[:operation]

    def initialize(contract_rate_card:, action_type:, reason:, planned_operation:, operation_id: nil, units: nil, units_history: nil, skip_if_prepaid: false)
      @skip_if_prepaid = skip_if_prepaid
      @operation_id = operation_id
      @contract_rate_card = contract_rate_card
      @action_type = action_type
      @reason = reason
      @planned_operation = planned_operation
      @units_history = units_history
      @units = units
      super
    end

    def call
      return result.not_found_failure!(resource: "contract_rate_card") unless contract_rate_card

      result.operation = ApplicationRecord.transaction(requires_new: true) do
        attributes = operation_attributes
        obligation = planned_operation.obligation
        if skip_if_prepaid
          preview = BillingOperation.new(contract_rate_card:, **attributes)
          inputs = ResolveReconciliationUnitsService.call!(operation: preview, obligation:).inputs
          next if inputs.values.all? { |segment| segment.fetch(:units) <= segment.fetch(:prepaid_units) }
        end
        operation = contract_rate_card.billing_operations.create!(attributes)
        Segments::CreateService.call!(operation:, obligation:, units_history:, inputs:)
        operation
      end
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    def operation_attributes
      {
        id: operation_id, organization: contract_rate_card.organization, customer: contract_rate_card.contract.customer,
        action_type:, reason:, billing_at: planned_operation.billing_at, units:,
        target_cycle_started_at: planned_operation.cycle_started_at,
        cycle_duration_in_days: planned_operation.obligation.cycle_duration_in_days,
        coverage_started_at: planned_operation.coverage_started_at, coverage_ended_at: planned_operation.coverage_ended_at
      }
    end

    attr_reader :contract_rate_card, :action_type, :reason, :planned_operation, :operation_id, :units, :units_history, :skip_if_prepaid
  end
end
