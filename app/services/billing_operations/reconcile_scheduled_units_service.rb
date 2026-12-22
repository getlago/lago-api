# frozen_string_literal: true

module BillingOperations
  # Called under the customer's billing-schedule lock. The clock date is a wake-up hint:
  # a price may have moved since the units were scheduled.
  class ReconcileScheduledUnitsService < BaseService
    Result = BaseResult[:operation]

    def initialize(term:, schedule:, timestamp:, from: nil)
      @from = from
      @term = term
      @schedule = schedule
      @timestamp = timestamp
      super
    end

    def call
      boundary = schedule&.next_segment_start(after_date: term.effective_date)
      if boundary && (from..timestamp).cover?(boundary)
        reconcile(boundary)
        return result if result.failure?

        boundary = nil
      end
      term.update!(reconcile_at: boundary) if term.reconcile_at != boundary
      result
    end

    private

    attr_reader :term, :schedule, :timestamp, :from

    delegate :contract_rate_card, to: :term

    def reconcile(boundary)
      obligation = schedule.obligation_at(boundary)
      return unless obligation

      operations = contract_rate_card.billing_operations.where(organization_id: term.organization_id)
      return if operations.units_changes.exists?(billing_at: boundary)

      renewals = operations.fixed_advance_renewals.where(cancelled_at: nil, target_cycle_started_at: obligation.cycle.started_at, billing_at: ..boundary)
      if renewals.missing_coverage.exists?
        return result.single_validation_failure!(field: :operation, error_code: "missing_saved_units")
      end

      coverage_end = renewals.where(coverage_started_at: ..boundary).where("coverage_ended_at > ?", boundary).maximum(:coverage_ended_at)
      return unless coverage_end

      adjustment = obligation.adjustment_from(boundary, until_time: coverage_end)
      result.operation = CreateService.call!(contract_rate_card:, action_type: "reconcile_advance_coverage", reason: "contract_units_change",
        planned_operation: Schedule::PlannedOperation.from_obligation(adjustment), units: term.units, skip_if_prepaid: true).operation
    end
  end
end
