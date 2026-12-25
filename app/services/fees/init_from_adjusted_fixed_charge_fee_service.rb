# frozen_string_literal: true

module Fees
  class InitFromAdjustedFixedChargeFeeService < InitFromAdjustedFeeBaseService
    private

    def init_adjusted_fee
      units = adjusted_fee.units

      Fee.new(
        invoice:,
        organization_id: invoice.organization_id,
        billing_entity_id: invoice.billing_entity_id,
        subscription:,
        fixed_charge:,
        **amount_attributes,
        amount_currency: currency,
        fee_type: :fixed_charge,
        invoiceable: fixed_charge,
        units:,
        total_aggregated_units: units,
        properties: boundaries.to_h,
        events_count: 0,
        taxes_amount_cents: 0,
        taxes_precise_amount_cents: 0.to_d,
        amount_details:,
        invoice_display_name: adjusted_fee.invoice_display_name
      )
    end

    def pricing_structure
      ChargeModels::PricingStructure.from_fixed_charge(fixed_charge)
    end

    def fixed_charge
      return adjusted_fee.fixed_charge if adjusted_fee.fixed_charge
      return adjusted_fee.fixed_charge_with_discarded if invoice.voided_invoice_id.present?

      nil
    end
  end
end
