# frozen_string_literal: true

module BillingOperations
  module Schedule
    # Turns the schedule's next obligation into what a billing operation stores.
    class BuildPlannedOperation < BaseService
      Result = BaseResult[:planned_operation]

      # Two ways to plan, and exactly one must be given:
      # - `at:` when nothing was billed yet from that instant (activation, clock reset, rate
      #   change, termination): the first obligation still open at it.
      # - `previous_operation:` a persisted operation: the first obligation whose coverage
      #   starts at or after its stored coverage end.
      def initialize(schedule:, at: nil, previous_operation: nil)
        raise ArgumentError, "pass either at: or previous_operation:" unless at.nil? ^ previous_operation.nil?

        @schedule = schedule
        @at = at
        @previous_operation = previous_operation
        super
      end

      def call
        obligation = if previous_operation
          schedule.next_obligation(from: previous_operation.coverage_ended_at)
        else
          schedule.obligation_at(at) || schedule.next_obligation(from: at)
        end

        result.planned_operation = PlannedOperation.from_obligation(obligation, after: previous_operation&.billing_at)
        result
      end

      private

      attr_reader :schedule, :at, :previous_operation
    end
  end
end
