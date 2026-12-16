# frozen_string_literal: true

module Fees
  class CreateTrueUpService < BaseService
    Result = BaseResult[:true_up_fee]
    # Records a true-up shares with its parent fee. `dup` copies their ids but drops the loaded records.
    SHARED_RECORDS = %i[organization billing_entity invoice subscription charge contract contract_rate_card rate_card_rate].freeze

    def initialize(fee:, used_amount_cents:, used_precise_amount_cents:, billing_segment: nil)
      @fee = fee
      @used_amount_cents = used_amount_cents
      @used_precise_amount_cents = used_precise_amount_cents
      @billing_segment = billing_segment
      @boundaries = BillingPeriodBoundaries.from_fee(fee)

      super
    end

    def call
      return result unless fee
      amount = Fees::AmountsService.call(
        currency: billing_segment ? Money::Currency.new(billing_segment.currency) : charge.plan.amount.currency,
        charge_model_result: ChargeModels::BaseService::Result.new,
        applied_pricing_unit:,
        true_up:
      ).true_up_amount

      return result unless amount

      true_up_fee = fee.dup
      true_up_fee.assign_attributes(
        amount_cents: amount.amount_cents,
        precise_amount_cents: amount.precise_amount_cents,
        unit_amount_cents: amount.unit_amount_cents,
        precise_unit_amount: amount.precise_unit_amount,
        pricing_unit_usage: amount.pricing_unit_usage,
        units: 1,
        total_aggregated_units: 1,
        events_count: 0,
        charge_filter_id: nil,
        product_filter_id: nil,
        properties: fee.properties.except("product_filter_values"),
        true_up_parent_fee: fee
      )
      SHARED_RECORDS.each do |name|
        parent = fee.association(name)
        record = parent.target if parent.loaded?
        # A loaded record can be a built one the parent does not point to.
        next unless record&.persisted? && record.id == true_up_fee[parent.reflection.foreign_key]

        true_up_fee.association(name).target = record
      end

      result.true_up_fee = true_up_fee
      result
    end

    private

    attr_reader :fee, :used_amount_cents, :used_precise_amount_cents, :boundaries, :billing_segment

    delegate :charge, :subscription, to: :fee

    def applied_pricing_unit
      if billing_segment
        Fees::AmountsService::AppliedPricingUnit.from_pricing_unit(
          pricing_unit: billing_segment.pricing_unit,
          conversion_rate: billing_segment.pricing_unit_conversion_rate
        )
      else
        Fees::AmountsService::AppliedPricingUnit.from_applied_pricing_unit(charge.applied_pricing_unit)
      end
    end

    def true_up
      if billing_segment
        Fees::AmountsService::TrueUp.new(
          minimum_amount_cents: billing_segment.prorated_min_amount_cents,
          used_amount_cents:,
          used_precise_amount_cents:
        )
      else
        Fees::AmountsService::TrueUp.new(
          minimum_amount_cents: charge.min_amount_cents,
          billed_days: subscription.date_diff_with_timezone(boundaries.charges_from_datetime.to_time, boundaries.charges_to_datetime.to_time),
          period_days: boundaries.charges_duration,
          used_amount_cents:,
          used_precise_amount_cents:
        )
      end
    end
  end
end
