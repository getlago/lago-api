# frozen_string_literal: true

module BillingOperations
  # Keep the requested quantities and limit pending adjustments to the remaining contract coverage.
  class ReplanUnitsChangesService < BaseService
    Result = BaseResult

    def initialize(changes:, schedule:, timestamp:)
      @changes = changes
      @schedule = schedule
      @timestamp = timestamp
      super
    end

    def call
      ApplicationRecord.transaction(requires_new: true) do
        changes.each { |operation| replan(operation) }
      end
      result
    end

    private

    attr_reader :changes, :schedule, :timestamp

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
      Segments::CreateService.call!(operation:, obligation: revised, units_history: history)
    end
  end
end
