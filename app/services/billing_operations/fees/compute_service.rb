# frozen_string_literal: true

module BillingOperations
  module Fees
    class ComputeService < BaseService
      Result = BaseResult[:fee, :true_up_fee]

      def initialize(billing_segment:)
        @billing_segment = billing_segment
        super
      end

      def call
        return result.not_found_failure!(resource: "rate") unless rate

        result.fee = fee
        result.true_up_fee = true_up_fee
        result
      end

      private

      attr_reader :billing_segment

      delegate :rate, :rate_card_rate, :rate_override, :contract_rate_card, to: :billing_segment
      delegate :product, :rate_card, to: :contract_rate_card

      def fee
        @fee ||= Fee.new(
          organization: billing_segment.organization,
          contract: billing_segment.contract,
          contract_rate_card:,
          invoiceable: product,
          fee_type: :product,
          rate_card_rate:,
          rate_override:,
          amount_cents: amount.amount_cents,
          amount_currency: currency,
          unit_amount_cents: amount.unit_amount_cents,
          precise_unit_amount: amount.precise_unit_amount,
          units:,
          taxes_amount_cents: 0,
          precise_amount_cents: amount.precise_amount_cents,
          amount_details: charge_model_result.amount_details,
          pricing_unit_usage: amount.pricing_unit_usage,
          pay_in_advance: rate_card.advance?,
          properties: boundaries.to_contract_fee_properties
        )
      end

      def true_up_fee
        return unless true_up_amount

        fee.dup.tap do |true_up_fee|
          true_up_fee.assign_attributes(
            amount_cents: true_up_amount.amount_cents,
            precise_amount_cents: true_up_amount.precise_amount_cents,
            units: 1,
            true_up_parent_fee: fee,
            unit_amount_cents: true_up_amount.unit_amount_cents,
            precise_unit_amount: true_up_amount.precise_unit_amount,
            pricing_unit_usage: true_up_amount.pricing_unit_usage
          )
        end
      end

      def amount
        fee_amounts.amount
      end

      def true_up_amount
        fee_amounts.true_up_amount
      end

      def fee_amounts
        @fee_amounts ||= ::Fees::AmountsService.call!(
          currency:,
          charge_model_result:,
          applied_pricing_unit:,
          true_up:
        )
      end

      def true_up
        if billing_segment.prepaid_units
          ::Fees::AmountsService::TrueUp.none
        else
          ::Fees::AmountsService::TrueUp.new(minimum_amount_cents: billing_segment.prorated_min_amount_cents)
        end
      end

      def currency
        @currency ||= Money::Currency.new(billing_segment.currency)
      end

      def applied_pricing_unit
        ::Fees::AmountsService::AppliedPricingUnit.from_pricing_unit(
          pricing_unit: billing_segment.pricing_unit,
          conversion_rate: billing_segment.pricing_unit_conversion_rate
        )
      end

      def units
        @units ||= full_units - billing_segment.prepaid_units.to_d
      end

      def full_units
        @full_units ||= billing_segment.units&.to_d ||
          ContractRateCards::UnitsHistory.for(contract_rate_card).units_at(billing_segment.started_at) || 0.to_d
      end

      def charge_model_result
        @charge_model_result ||= begin
          priced = price(full_units)
          apply_prepaid_coverage(priced) if billing_segment.prepaid_units
          priced
        end
      end

      def apply_prepaid_coverage(priced)
        prepaid = price(billing_segment.prepaid_units.to_d)
        subunit = billing_segment.pricing_unit&.subunit_to_unit || currency.subunit_to_unit
        minimum = billing_segment.prorated_min_amount_cents / subunit
        covered_amount = [prepaid.amount, minimum].max
        priced.amount = [priced.amount - covered_amount, 0.to_d].max
        priced.unit_amount = units.zero? ? 0.to_d : priced.amount / units
        priced.amount_details = if priced.amount_details.key?(:graduated_ranges) && prepaid.amount >= minimum
          {graduated_ranges: additional_tiers(priced.amount_details.fetch(:graduated_ranges), prepaid.amount_details.fetch(:graduated_ranges))}
        else
          {}
        end
      end

      def additional_tiers(tiers, prepaid_tiers)
        tiers.zip(prepaid_tiers).filter_map do |tier, prepaid|
          next tier unless prepaid

          extra_units = tier.fetch(:units).to_d - prepaid.fetch(:units).to_d
          next unless extra_units.positive?

          # The flat fee was already paid when the customer first reached this tier.
          extra_amount = tier.fetch(:per_unit_total_amount) - prepaid.fetch(:per_unit_total_amount)
          tier.merge(units: extra_units.to_s, flat_unit_amount: 0.to_d,
            per_unit_total_amount: extra_amount, total_with_flat_amount: extra_amount)
        end
      end

      def price(quantity)
        ChargeModels::Factory.new_instance(
          pricing_structure: ChargeModels::PricingStructure.from_billing_segment(billing_segment),
          aggregation_result: aggregation_result(quantity),
          period_ratio: billing_segment.elapsed_period_ratio,
          calculate_projected_usage: false
        ).apply
      end

      def boundaries
        BillingPeriodBoundaries.new(
          from_datetime: billing_segment.started_at,
          to_datetime: billing_segment.ended_at,
          charges_from_datetime: billing_segment.started_at,
          charges_to_datetime: billing_segment.ended_at,
          charges_duration: billing_segment.duration_in_days,
          timestamp: billing_segment.billing_at
        )
      end

      def aggregation_result(quantity)
        prorated_units = quantity * billing_segment.proration_ratio
        BillableMetrics::Aggregations::BaseService::Result.new.tap do |aggregation_result|
          aggregation_result.aggregation = prorated_units
          aggregation_result.current_usage_units = prorated_units
          aggregation_result.full_units_number = quantity
          aggregation_result.count = 1
          aggregation_result.precise_total_amount_cents = 0
          aggregation_result.options = {running_total: []}
        end
      end
    end
  end
end
