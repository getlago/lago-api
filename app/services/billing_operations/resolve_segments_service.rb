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
      result.billing_segments = operation.segments.map do |row|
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
