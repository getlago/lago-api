# frozen_string_literal: true

module BillingOperations
  # The original change stays in units history. Only its replacement can be billed.
  class ReplanUnitsChangesService < BaseService
    Result = BaseResult[:billing_operations]
    SavedSegment = Data.define(:started_at, :ended_at, :rate, :rate_override, :units, :prepaid_units)
    private_constant :SavedSegment

    def initialize(changes:, schedule:, timestamp:)
      @changes = changes
      @schedule = schedule
      @timestamp = timestamp
      super
    end

    def call
      result.billing_operations = ApplicationRecord.transaction(requires_new: true) do
        pending_changes.filter_map { |change| replace(change) }
      end
      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :changes, :schedule, :timestamp

    # Recheck under lock so a retry with stale records cannot create a second replacement.
    def pending_changes
      return [] if changes.empty?

      BillingOperation.units_changes.due_for_processing(timestamp)
        .where(organization_id: changes.first.organization_id, id: changes.map(&:id))
        .order(:billing_at, :id).lock
        .preload(segments: [:rate_card_rate, :rate_override], contract_rate_card: [:organization, {contract: :customer}, {rate_card: :product}])
    end

    def replace(change)
      change.update!(cancelled_at: timestamp, cancellation_reason: :contract_termination)
      obligation = schedule&.obligations_for_cycle(change.target_cycle_started_at)&.first
      return unless obligation

      segments = replacement_segments(change, obligation.cycle.ended_at)
      return if segments.empty?

      revised = obligation.with(segments:, billing_at: change.billing_at)
      CreateService.call!(contract_rate_card: change.contract_rate_card, action_type: "reconcile_advance_coverage",
        reason: :contract_termination, units: change.units, planned_operation: Schedule::PlannedOperation.from_obligation(revised)).operation
    end

    # A catalog edit can move a price boundary. Only the end of the cycle comes from the new schedule.
    def replacement_segments(change, ends_at)
      change.segments.filter_map do |row|
        next if row.started_at >= ends_at
        if row.units.nil? || row.prepaid_units.nil?
          result.single_validation_failure!(field: :operation, error_code: "missing_saved_units").raise_if_error!
        end

        SavedSegment.new(started_at: row.started_at, ended_at: [row.ended_at, ends_at].min,
          rate: row.rate_card_rate, rate_override: row.rate_override, units: row.units, prepaid_units: row.prepaid_units)
      end
    end
  end
end
