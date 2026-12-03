# frozen_string_literal: true

module BillingOperations
  class SavePricingInputsService < BaseService
    Result = BaseResult

    def initialize(operation:, segments:)
      @operation = operation
      @segments = segments
      super
    end

    def call
      return result if segments.empty?

      ActiveRecord::Base.transaction do
        rows = segments.map do |segment|
          operation.segments.find do |saved|
            saved.started_at == segment.started_at && saved.ended_at == BillingSegment.exclusive_end(segment.ended_at) &&
              saved.rate_card_rate_id == segment.rate_card_rate_id && saved.rate_override_id == segment.rate_override_id
          end
        end
        if rows.any?(&:nil?)
          return result.single_validation_failure!(field: :operation, error_code: "missing_billing_segments")
        end

        rows.zip(segments).each do |row, segment|
          row.update!(rate_properties: segment.rate_properties, currency: segment.currency, pricing_unit: segment.pricing_unit,
            units: segment.units, prepaid_units: segment.prepaid_units, units_intervals: segment.units_intervals)
        end
      end
      result
    rescue ActiveRecord::RecordInvalid => error
      result.record_validation_failure!(record: error.record)
    end

    private

    attr_reader :operation, :segments
  end
end
