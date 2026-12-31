# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::InitFromAdjustedFixedChargeFeeService do
  subject(:result) { described_class.call(adjusted_fee:, boundaries:, properties:) }

  let(:subscription) do
    create(
      :subscription,
      status: :active,
      started_at: Time.zone.parse("2022-03-15")
    )
  end

  let(:organization) { invoice.organization }
  let(:billing_entity) { organization.default_billing_entity }

  let(:invoice) { create(:invoice, :draft) }

  let(:fixed_charge) do
    create(
      "fixed_charge",
      plan: subscription.plan,
      charge_model: "standard",
      properties: {
        amount: "20"
      }
    )
  end

  let(:fixed_charge_fee) do
    create(:fixed_charge_fee, invoice:, subscription:, fixed_charge:)
  end

  let(:boundaries) do
    {
      fixed_charges_from_datetime: subscription.started_at.beginning_of_day,
      fixed_charges_to_datetime: subscription.started_at.end_of_month.end_of_day
    }
  end

  let(:properties) { fixed_charge.properties }

  context "with adjusted units" do
    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        fee: fixed_charge_fee,
        invoice:,
        subscription:,
        fixed_charge:,
        properties: {},
        fee_type: "fixed_charge",
        adjusted_units: true,
        adjusted_amount: false,
        units: 5
      )
    end

    it "initializes a fixed charge fee with adjusted units" do
      expect(result).to be_success
      expect(result.fee).to be_a(Fee)
      expect(result.fee).to have_attributes(
        id: nil,
        organization:,
        billing_entity:,
        invoice:,
        subscription:,
        fixed_charge:,
        invoiceable: fixed_charge,
        fee_type: "fixed_charge",
        amount_cents: 10_000,
        precise_amount_cents: 10_000.0,
        precise_unit_amount: 20,
        unit_amount_cents: 2_000,
        taxes_precise_amount_cents: 0.0,
        amount_currency: "EUR",
        units: 5,
        events_count: 0,
        payment_status: "pending",
        pricing_unit_usage: nil,
        amount_details: be_a(Hash)
      )
    end

    context "when fixed charge is prorated" do
      let(:fixed_charge) do
        create(
          "fixed_charge",
          plan: subscription.plan,
          charge_model: "standard",
          prorated: true,
          properties: {amount: "20"}
        )
      end

      it "skips proration and initializes a fixed charge fee with adjusted units" do
        expect(result).to be_success
        expect(result.fee).to have_attributes(
          id: nil,
          organization:,
          billing_entity:,
          invoice:,
          subscription:,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          amount_cents: 10_000,
          precise_amount_cents: 10_000.0,
          precise_unit_amount: 20,
          unit_amount_cents: 2_000,
          taxes_precise_amount_cents: 0.0,
          amount_currency: "EUR",
          units: 5,
          events_count: 0,
          payment_status: "pending",
          pricing_unit_usage: nil,
          amount_details: be_a(Hash)
        )
      end
    end

    context "when the fixed charge is paid in advance" do
      let(:fixed_charge) { create(:fixed_charge, :pay_in_advance, plan: subscription.plan) }

      # Current behaviour: the adjusted fee is not flagged, while a regular fee of the same fixed charge has the flag set.
      it "initializes a fee without the pay in advance flag" do
        expect(result.fee).to have_attributes(fixed_charge:, pay_in_advance: false)
      end
    end

    context "when the unit amount has a fraction of a cent" do
      let(:fixed_charge) do
        create(:fixed_charge, plan: subscription.plan, charge_model: "standard", properties: {amount: "0.336"})
      end
      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          fee: fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          properties: {},
          fee_type: "fixed_charge",
          adjusted_units: true,
          adjusted_amount: false,
          units: BigDecimal("2.8125")
        )
      end

      it "truncates the unit cents and rounds the total" do
        expect(result.fee).to have_attributes(
          units: BigDecimal("2.8125"),
          amount_cents: 95, # 2.8125 * 33.6 = 94.5
          precise_amount_cents: 94.5,
          unit_amount_cents: 33, # 33.6 truncated by the integer attribute
          precise_unit_amount: BigDecimal("0.336")
        )
      end
    end

    context "when the currency has no subunit" do
      let(:invoice) { create(:invoice, :draft, currency: "JPY") }
      let(:fixed_charge) do
        create(:fixed_charge, plan: subscription.plan, charge_model: "standard", properties: {amount: "0.336"})
      end
      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          fee: fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          properties: {},
          fee_type: "fixed_charge",
          adjusted_units: true,
          adjusted_amount: false,
          units: 8
        )
      end

      it "rounds the total to the currency exponent" do
        expect(result.fee).to have_attributes(
          amount_currency: "JPY",
          amount_cents: 3, # 8 * 0.336 = 2.688, rounded to the yen
          precise_amount_cents: BigDecimal("2.688"),
          unit_amount_cents: 0, # 0.336 truncated by the integer attribute
          precise_unit_amount: BigDecimal("0.336")
        )
      end
    end

    context "when the fixed charge is discarded after being loaded on the adjusted fee" do
      before do
        adjusted_fee
        fixed_charge.discard!
      end

      it "initializes a fee with the discarded fixed charge" do
        expect(result).to be_success
        expect(result.fee).to have_attributes(
          invoice:,
          fixed_charge:,
          invoiceable: fixed_charge,
          units: 5,
          amount_cents: 10_000, # 5 units * 2000
          precise_amount_cents: 10_000,
          unit_amount_cents: 2_000,
          precise_unit_amount: 20
        )
      end
    end

    context "when the adjusted fee is reloaded after its fixed charge is discarded" do
      before do
        adjusted_fee
        fixed_charge.discard!
        adjusted_fee.reload
      end

      # Current behavior: a reloaded adjusted fee no longer finds its discarded fixed charge, and only an invoice
      # regenerated from a voided one falls back to it. An adjusted fee with the fixed charge already loaded does not raise.
      it "raises an error" do
        expect { result }.to raise_error(NotImplementedError, "Chargeable: NilClass is not implemented")
      end

      context "when the invoice is regenerated from a voided one" do
        let(:voided_invoice) { create(:invoice, :voided) }
        let(:invoice) do
          create(:invoice, :draft, customer: voided_invoice.customer, voided_invoice_id: voided_invoice.id)
        end

        it "initializes a fee with the discarded fixed charge" do
          expect(result).to be_success
          expect(result.fee).to have_attributes(
            invoice:,
            fixed_charge:,
            invoiceable: fixed_charge,
            units: 5,
            amount_cents: 10_000, # 5 units * 2000
            unit_amount_cents: 2_000
          )
        end
      end
    end

    context "when the given properties differ from those of the fixed charge" do
      let(:properties) { {"amount" => "10"} }

      it "applies the given properties" do
        expect(result.fee).to have_attributes(amount_cents: 5_000, unit_amount_cents: 1_000) # 5 * 10.00, not 5 * 20.00
      end
    end

    context "when the charge model fails" do
      let(:error_result) do
        ChargeModels::StandardService::Result.new.service_failure!(code: "error", message: "message")
      end

      before do
        allow(ChargeModels::StandardService).to receive(:new)
          .and_return(instance_double(ChargeModels::StandardService, apply: error_result))
      end

      it "returns the error without a fee" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ServiceFailure)
        expect(result.error.code).to eq("error")
        expect(result.error.error_message).to eq("message")
        expect(result.fee).to be_nil
      end
    end
  end

  context "with adjusted amount" do
    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        fee: fixed_charge_fee,
        invoice:,
        subscription:,
        fixed_charge:,
        properties:,
        fee_type: "fixed_charge",
        adjusted_units: false,
        adjusted_amount: true,
        units: 10,
        unit_amount_cents: 500,
        unit_precise_amount_cents: 500
      )
    end

    it "initializes a fixed charge fee with adjusted amount" do
      expect(result).to be_success
      expect(result.fee).to be_a(Fee)
      expect(result.fee).to have_attributes(
        id: nil,
        organization:,
        billing_entity:,
        invoice:,
        subscription:,
        fixed_charge:,
        invoiceable: fixed_charge,
        fee_type: "fixed_charge",
        amount_cents: 5_000,
        precise_amount_cents: 5_000.0,
        amount_currency: "EUR",
        units: 10,
        unit_amount_cents: 500,
        precise_unit_amount: 5,
        events_count: 0,
        payment_status: "pending"
      )
    end

    it "does not include amount_details when amount is adjusted" do
      expect(result.fee.amount_details).to eq({})
    end

    context "when units are 0" do
      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          fee: fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          properties:,
          fee_type: "fixed_charge",
          adjusted_units: false,
          adjusted_amount: true,
          units: 0,
          unit_amount_cents: 0,
          unit_precise_amount_cents: 0.0
        )
      end

      it "initializes a fixed charge fee with zero units" do
        expect(result).to be_success
        expect(result.fee).to be_a(Fee)
        expect(result.fee).to have_attributes(
          id: nil,
          organization:,
          billing_entity:,
          invoice:,
          subscription:,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          amount_cents: 0,
          precise_amount_cents: 0.0,
          taxes_precise_amount_cents: 0.0,
          amount_currency: "EUR",
          units: 0,
          unit_amount_cents: 0,
          precise_unit_amount: 0,
          events_count: 0,
          payment_status: "pending"
        )
      end
    end

    context "when fixed charge is prorated" do
      let(:fixed_charge) do
        create(
          "fixed_charge",
          plan: subscription.plan,
          charge_model: "standard",
          prorated: true,
          properties: {amount: "20"}
        )
      end

      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          fee: fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          properties:,
          fee_type: "fixed_charge",
          adjusted_units: false,
          adjusted_amount: true,
          units: 10,
          unit_amount_cents: 350,
          unit_precise_amount_cents: 350.0
        )
      end

      it "calculates amounts using the adjusted unit price" do
        expect(result).to be_success
        expect(result.fee).to have_attributes(
          id: nil,
          organization:,
          billing_entity:,
          invoice:,
          subscription:,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          amount_cents: 3_500,
          precise_amount_cents: 3_500.0,
          taxes_precise_amount_cents: 0.0,
          amount_currency: "EUR",
          units: 10,
          unit_amount_cents: 350,
          precise_unit_amount: 3.5,
          events_count: 0,
          payment_status: "pending"
        )
      end
    end

    context "when the unit amount has a fraction of a cent" do
      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          fee: fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          properties:,
          fee_type: "fixed_charge",
          adjusted_units: false,
          adjusted_amount: true,
          units: 3,
          unit_amount_cents: 34,
          unit_precise_amount_cents: BigDecimal("33.5")
        )
      end

      it "rounds the unit cents and the total" do
        expect(result.fee).to have_attributes(
          units: 3,
          amount_cents: 101, # 3 * 33.5 = 100.5
          precise_amount_cents: 100.5,
          unit_amount_cents: 34, # 33.5 rounded, the units branch truncates
          precise_unit_amount: BigDecimal("0.335")
        )
      end
    end

    context "when the adjusted fee is reloaded after its fixed charge is discarded" do
      before do
        adjusted_fee
        fixed_charge.discard!
        adjusted_fee.reload
      end

      # Current behavior: the amount branch does not read the fixed charge, so it does not raise as the units branch does.
      it "initializes a fee without a fixed charge" do
        expect(result).to be_success
        expect(result.fee).to have_attributes(fixed_charge_id: nil, invoiceable: nil, amount_cents: 5_000) # 10 * 500
      end
    end
  end

  context "with adjusted display name" do
    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        fee: fixed_charge_fee,
        invoice:,
        subscription:,
        fixed_charge:,
        properties:,
        fee_type: "fixed_charge",
        adjusted_units: false,
        adjusted_amount: false,
        invoice_display_name: "Custom Fixed Charge Name",
        units: 5
      )
    end

    it "initializes a fixed charge fee with adjusted display name" do
      expect(result).to be_success
      expect(result.fee).to be_a(Fee)
      expect(result.fee).to have_attributes(
        id: nil,
        organization:,
        billing_entity:,
        invoice:,
        subscription:,
        fixed_charge:,
        invoiceable: fixed_charge,
        fee_type: "fixed_charge",
        invoice_display_name: "Custom Fixed Charge Name",
        events_count: 0,
        payment_status: "pending"
      )
    end
  end

  context "with graduated charge model" do
    let(:fixed_charge) do
      create(
        "fixed_charge",
        plan: subscription.plan,
        charge_model: "graduated",
        properties: {
          graduated_ranges: [
            {
              from_value: 0,
              to_value: 10,
              per_unit_amount: "1",
              flat_amount: "5"
            },
            {
              from_value: 11,
              to_value: nil,
              per_unit_amount: "0.5",
              flat_amount: "10"
            }
          ]
        }
      )
    end

    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        fee: fixed_charge_fee,
        invoice:,
        subscription:,
        fixed_charge:,
        properties:,
        fee_type: "fixed_charge",
        adjusted_units: true,
        adjusted_amount: false,
        units: 15,
        grouped_by: {"cloud" => "aws"}
      )
    end

    it "initializes a fixed charge fee with graduated charge model applied to adjusted units" do
      expect(result).to be_success
      expect(result.fee).to be_a(Fee)
      expect(result.fee).to have_attributes(
        id: nil,
        invoice:,
        fixed_charge:,
        amount_cents: 2750, # 5 + (10 * 1) + 10 + (5 * 0.5) = 27.50
        precise_amount_cents: 2750.0,
        amount_currency: "EUR",
        units: 15,
        fee_type: "fixed_charge",
        payment_status: "pending"
      )
    end

    it "initializes a fee with the amount details and the period of the invoice" do
      expect(result.fee).to have_attributes(
        invoiceable_type: "FixedCharge",
        grouped_by: {}, # the group of the adjusted fee is not copied
        total_aggregated_units: 15,
        taxes_amount_cents: 0,
        properties: {
          "fixed_charges_from_datetime" => "2022-03-15T00:00:00.000Z",
          "fixed_charges_to_datetime" => "2022-03-31T23:59:59.999Z"
        },
        amount_details: {
          "graduated_ranges" => [
            {
              "from_value" => 0,
              "to_value" => 10,
              "flat_unit_amount" => "5.0",
              "per_unit_amount" => "1.0",
              "units" => "10.0",
              "per_unit_total_amount" => "10.0",
              "total_with_flat_amount" => "15.0"
            },
            {
              "from_value" => 11,
              "to_value" => nil,
              "flat_unit_amount" => "10.0",
              "per_unit_amount" => "0.5",
              "units" => "5.0",
              "per_unit_total_amount" => "2.5",
              "total_with_flat_amount" => "12.5"
            }
          ]
        }
      )
    end

    context "when the amount is adjusted" do
      let(:adjusted_fee) do
        create(
          :adjusted_fee,
          fee: fixed_charge_fee,
          invoice:,
          subscription:,
          fixed_charge:,
          fee_type: "fixed_charge",
          adjusted_amount: true,
          units: 15,
          unit_precise_amount_cents: 200,
          grouped_by: {"cloud" => "aws"},
          invoice_display_name: "Adjusted name"
        )
      end

      it "ignores the charge model and keeps the name and the period" do
        expect(result.fee).to have_attributes(
          invoice_display_name: "Adjusted name",
          grouped_by: {}, # the group of the adjusted fee is not copied
          amount_cents: 3_000, # 15 * 200
          properties: {
            "fixed_charges_from_datetime" => "2022-03-15T00:00:00.000Z",
            "fixed_charges_to_datetime" => "2022-03-31T23:59:59.999Z"
          },
          amount_details: {}
        )
      end
    end
  end
end
