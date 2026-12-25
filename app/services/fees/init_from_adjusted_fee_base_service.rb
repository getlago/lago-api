# frozen_string_literal: true

module Fees
  class InitFromAdjustedFeeBaseService < ::BaseService
    Result = BaseResult[:fee]

    def initialize(adjusted_fee:, boundaries:, properties:)
      @adjusted_fee = adjusted_fee
      @boundaries = boundaries
      @properties = properties

      super
    end

    def call
      if adjusted_fee.adjusted_units? && amount_result.failure?
        return result.fail_with_error!(amount_result.error)
      end

      result.fee = init_adjusted_fee
      result
    end

    private

    attr_reader :adjusted_fee, :boundaries, :properties

    delegate :invoice, :subscription, to: :adjusted_fee

    def init_adjusted_fee
      raise NotImplementedError
    end

    def pricing_structure
      raise NotImplementedError
    end

    def currency
      @currency ||= invoice.total_amount.currency
    end

    def amount_details
      adjusted_fee.adjusted_units? ? amount_result.amount_details : {}
    end

    def amount_attributes
      if adjusted_fee.adjusted_units?
        rounded_amount = amount_result.amount.round(currency.exponent)

        {
          amount_cents: rounded_amount * currency.subunit_to_unit,
          precise_amount_cents: amount_result.amount * currency.subunit_to_unit.to_d,
          unit_amount_cents: amount_result.unit_amount * currency.subunit_to_unit,
          precise_unit_amount: amount_result.unit_amount
        }
      else
        unit_precise_amount_cents = adjusted_fee.unit_precise_amount_cents
        precise_amount_cents = adjusted_fee.units * unit_precise_amount_cents

        {
          amount_cents: precise_amount_cents.round,
          precise_amount_cents:,
          unit_amount_cents: unit_precise_amount_cents.round,
          precise_unit_amount: unit_precise_amount_cents / currency.subunit_to_unit
        }
      end
    end

    def amount_result
      return @amount_result if defined?(@amount_result)

      # Built before the pricing structure is read: a missing usage charge raises on `dynamic?`, not in `PricingStructure`.
      aggregation_result = build_aggregation_result

      @amount_result = ChargeModels::Factory
        .new_instance(
          pricing_structure: pricing_structure.with(properties:),
          aggregation_result:
        )
        .apply
    end

    def build_aggregation_result
      aggregation_result = BillableMetrics::Aggregations::BaseService::Result.new
      aggregation_result.aggregation = adjusted_fee.units
      aggregation_result.current_usage_units = adjusted_fee.units
      aggregation_result.full_units_number = adjusted_fee.units
      aggregation_result.count = 0
      aggregation_result
    end
  end
end
