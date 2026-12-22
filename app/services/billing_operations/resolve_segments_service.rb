# frozen_string_literal: true

module BillingOperations
  # Resolves a persisted operation's slices in its stored cycle without changing its identity.
  class ResolveSegmentsService < BaseService
    Result = BaseResult[:billing_segments]

    def initialize(operation:, pricing_units_by_code: nil)
      @operation = operation
      @pricing_units_by_code = pricing_units_by_code
      super
    end

    def call
      result.billing_segments = operation.segments.filter_map do |row|
        if operation.units_adjustment?
          if row.units.nil? || row.prepaid_units.nil?
            return result.single_validation_failure!(field: :operation, error_code: "missing_saved_units")
          end
          next if row.units <= row.prepaid_units
        end

        BillingSegments::BuildService.from_operation_segment!(row:, pricing_units_by_code:).billing_segment
      end
      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :operation, :pricing_units_by_code
  end
end
