# frozen_string_literal: true

module Fees
  class InitFromAdjustedChargeFeeService < InitFromAdjustedFeeBaseService
    private

    def init_adjusted_fee
      units = adjusted_fee.units

      Fee.new(
        invoice:,
        organization_id: invoice.organization_id,
        billing_entity_id: invoice.billing_entity_id,
        subscription:,
        charge:,
        **amount_attributes,
        amount_currency: currency,
        fee_type: :charge,
        invoiceable_type: "Charge",
        invoiceable: charge,
        units:,
        total_aggregated_units: units,
        properties: boundaries.to_h,
        events_count: 0,
        payment_status: :pending,
        taxes_amount_cents: 0,
        taxes_precise_amount_cents: 0.to_d,
        amount_details:,
        invoice_display_name: adjusted_fee.invoice_display_name,
        grouped_by: adjusted_fee.grouped_by,
        charge_filter_id: charge_filter&.id,
        pricing_unit_usage:
      )
    end

    def amount_attributes
      if charge.applied_pricing_unit
        pricing_unit_usage
          .to_fiat_currency_cents(currency)
          .slice(:amount_cents, :precise_amount_cents, :unit_amount_cents, :precise_unit_amount)
      else
        super
      end
    end

    def build_aggregation_result
      aggregation_result = super
      aggregation_result.precise_total_amount_cents = 0 if charge.dynamic?
      aggregation_result
    end

    def pricing_structure
      ChargeModels::PricingStructure.from_charge(charge)
    end

    def pricing_unit_usage
      return @pricing_unit_usage if defined?(@pricing_unit_usage)

      unless charge.applied_pricing_unit
        @pricing_unit_usage = nil
        return
      end

      if adjusted_fee.adjusted_units?
        amount = amount_result.amount
        unit_amount = amount_result.unit_amount
      else
        precise_amount_cents = adjusted_fee.units * adjusted_fee.unit_precise_amount_cents
        amount = precise_amount_cents / charge.pricing_unit.subunit_to_unit.to_d
        unit_amount = adjusted_fee.unit_precise_amount_cents / charge.pricing_unit.subunit_to_unit.to_d
      end

      @pricing_unit_usage = PricingUnitUsage.build_from_fiat_amounts(
        amount:,
        unit_amount:,
        applied_pricing_unit: charge.applied_pricing_unit
      )
    end

    def charge
      return adjusted_fee.charge if adjusted_fee.charge
      return adjusted_fee.charge_with_discarded if invoice.voided_invoice_id.present?

      nil
    end

    def charge_filter
      return adjusted_fee.charge_filter if adjusted_fee.charge_filter
      return adjusted_fee.charge_filter_with_discarded if invoice.voided_invoice_id.present?

      nil
    end
  end
end
