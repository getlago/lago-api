# frozen_string_literal: true

module BillingOperations
  # A cancelled renewal no longer covers the seats in its pending adjustments.
  # Keep the requested quantities and replan only against the replacement coverage.
  class ReplanUnitsChangesService < BaseService
    Result = BaseResult

    def initialize(contract_rate_card:, cycle_starts:, schedule:, timestamp:)
      @contract_rate_card = contract_rate_card
      @cycle_starts = cycle_starts
      @schedule = schedule
      @timestamp = timestamp
      super
    end

    def call
      changes = contract_rate_card.units_changes.pending.where(target_cycle_started_at: cycle_starts)
      ApplicationRecord.transaction(requires_new: true) do
        changes.order(:billing_at).each { |operation| replan(operation) }
      end
      result
    end

    private

    attr_reader :contract_rate_card, :cycle_starts, :schedule, :timestamp

    def replan(operation)
      obligation = schedule&.obligation_at(operation.billing_at)

      saved = operation.segments.to_a
      segments = Array(obligation&.segments).flat_map do |segment|
        saved.filter_map do |row|
          from = [segment.started_at, row.started_at].max
          to = [segment.ended_at, row.ended_at].min
          segment.with(started_at: from, ended_at: to) if from < to
        end
      end
      if segments.empty?
        operation.update!(cancelled_at: timestamp, cancellation_reason: :contract_termination)
        return
      end

      revised = obligation.with(segments:, billing_at: operation.billing_at)
      history = ContractRateCards::UnitsHistory.new(terms: [], changes: saved.map { [it.started_at, it.units] }, schedule: nil)
      operation.segments.delete_all(:delete_all)
      operation.update!(coverage_started_at: revised.coverage_started_at, coverage_ended_at: revised.coverage_ended_at)
      SaveSegmentsService.call!(operation:, obligation: revised, units_history: history)
    end
  end
end
