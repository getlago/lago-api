# frozen_string_literal: true

require "rails_helper"

RSpec.describe AdjustedFees::EstimateService do
  subject(:result) { described_class.call(invoice:, params:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:customer, refind: true) { create_default(:customer) }
  let_it_be(:plan, refind: true) { create(:plan, organization:, interval: "monthly") }

  let_it_be(:started_at) { Time.zone.now - 2.years }
  let_it_be(:subscription, refind: true) do
    create(
      :subscription,
      plan:,
      subscription_at: started_at,
      started_at:,
      created_at: started_at
    )
  end
  let_it_be(:invoice, refind: true) do
    create(
      :invoice,
      :voided,
      :with_subscriptions,
      organization:,
      customer:,
      subscriptions: [subscription],
      currency: "EUR"
    )
  end

  let(:timestamp) { Time.zone.now - 1.year }
  let(:fee_subscription) do
    create(
      :fee,
      invoice: invoice,
      subscription:,
      fee_type: :subscription,
      precise_unit_amount: 20.00,
      units: 10
    )
  end

  before do
    fee_subscription
  end

  context "when fee does not exist" do
    let(:params) do
      {
        invoice_subscription_id: subscription.id,
        fee_id: "invalid_id",
        units: 5
      }
    end

    it "returns not found error" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.message).to eq("fee_not_found")
    end
  end

  context "when adjusting subscription fees" do
    context "when adjusting invoice display name" do
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          invoice_display_name: "new-dis-name"
        }
      end

      it "returns adjusted fee in the result" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee.invoice_display_name).to eq "new-dis-name"
        expect(result.fee.units).to eq 10
        expect(result.fee.precise_unit_amount).to eq 20.00
      end
    end

    context "when adjusting units" do
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 5,
          invoice_display_name: "new-dis-name"
        }
      end

      it "returns adjusted fee in the result" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee.invoice_display_name).to eq "new-dis-name"
        expect(result.fee.units).to eq 5
      end
    end

    context "when adjusting units and unit amount" do
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 15,
          unit_precise_amount: 12.002,
          invoice_display_name: "new-dis-name"
        }
      end

      it "returns adjusted fee in the result" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).to have_attributes(
          units: 15.0,
          unit_amount_cents: 1200,
          precise_unit_amount: 12.002,
          invoice_display_name: "new-dis-name"
        )
      end
    end

    context "when adjusting units on a unit amount with no exact Float representation" do
      let(:fee_subscription) do
        create(
          :fee,
          invoice:,
          subscription:,
          fee_type: :subscription,
          unit_amount_cents: 9032,
          precise_unit_amount: BigDecimal("90.32"),
          units: 1
        )
      end
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 3
        }
      end

      it "returns the exact unit amount" do
        expect(result.fee).to have_attributes(
          units: 3,
          amount_cents: 27_096, # 3 units * 9032 cents
          unit_amount_cents: 9032,
          precise_unit_amount: BigDecimal("90.32") # 9032 cents / 100
        )
      end
    end

    # 4.02 * 100 as a Float is 401.99999999999994, which keeps its noise at the fee's 15-decimal scale.
    [["0.07", 7], ["4.02", 402]].each do |unit_precise_amount, unit_cents|
      context "when adjusting the unit amount to #{unit_precise_amount}" do
        let(:params) do
          {
            fee_id: fee_subscription.id,
            subscription_id: fee_subscription.subscription_id,
            units: 3,
            unit_precise_amount:
          }
        end

        it "returns the exact unit amount" do
          expect(result.fee).to have_attributes(
            units: 3,
            amount_cents: 3 * unit_cents,
            unit_amount_cents: unit_cents,
            precise_unit_amount: BigDecimal(unit_precise_amount) # unit_cents / 100
          )
        end
      end
    end

    context "when adjusting the unit amount with a huge exponent" do
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 3,
          unit_precise_amount: "1e200000000"
        }
      end

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq({unit_precise_amount: ["value_is_out_of_range"]})
      end
    end

    context "when adjusting the unit amount to 16 integer digits" do
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 1,
          unit_precise_amount: "1#{"0" * 15}"
        }
      end

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({unit_precise_amount: ["value_is_out_of_range"]})
      end
    end

    context "when units times the unit amount exceed what the fee amount_cents holds" do
      # 100 units * 999_999_999_999_999 * 100 (EUR subunit) = 9.99e18 > 2**63 - 1
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 100,
          unit_precise_amount: "9" * 15
        }
      end

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({unit_precise_amount: ["value_is_out_of_range"]})
      end
    end

    context "when adjusting only the units to a fee amount above what amount_cents holds" do
      # 1e17 units * 2000 cents (fee unit amount of 20.00 EUR) = 2e20 > 2**63 - 1
      let(:fee_subscription) do
        create(:fee, invoice:, subscription:, fee_type: :subscription, unit_amount_cents: 2000, precise_unit_amount: 20.00, units: 10)
      end
      let(:params) do
        {
          fee_id: fee_subscription.id,
          subscription_id: fee_subscription.subscription_id,
          units: 1e17
        }
      end

      it "returns a validation failure on the units" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({units: ["value_is_out_of_range"]})
      end
    end

    %w[NaN Infinity].each do |unit_precise_amount|
      context "when adjusting the unit amount to #{unit_precise_amount}" do
        let(:params) do
          {
            fee_id: fee_subscription.id,
            subscription_id: fee_subscription.subscription_id,
            units: 3,
            unit_precise_amount:
          }
        end

        it "returns a zero unit amount" do
          expect(result).to be_success
          expect(result.fee).to have_attributes(units: 3, amount_cents: 0, unit_amount_cents: 0, precise_unit_amount: 0)
        end
      end
    end

    context "with presentation_breakdowns" do
      before do
        create(:presentation_breakdown, fee: fee_subscription, presentation_by: {"department" => "eng"}, units: 6)
        create(:presentation_breakdown, fee: fee_subscription, presentation_by: {"department" => "sales"}, units: 4)
        fee_subscription.reload
      end

      context "when adjusting units" do
        let(:params) do
          {
            fee_id: fee_subscription.id,
            subscription_id: fee_subscription.subscription_id,
            units: 5
          }
        end

        it "returns the fee without presentation_breakdowns" do
          expect(result.fee.presentation_breakdowns).to be_empty
        end
      end

      context "when keeping units the same" do
        let(:params) do
          {
            fee_id: fee_subscription.id,
            subscription_id: fee_subscription.subscription_id,
            units: 10
          }
        end

        it "returns the fee without presentation_breakdowns" do
          expect(fee_subscription.units).to eq(result.fee.units)
          expect(result.fee.presentation_breakdowns).to be_empty
        end
      end
    end

    context "when the stored fee is prorated" do
      let(:fee_subscription) { create(:fee, invoice:, subscription:, fee_type: :subscription, **stored_fee_attributes) }
      let(:params) do
        {
          fee_id: fee_subscription.id,
          units: adjustment[:units],
          unit_precise_amount: adjustment[:unit_amount],
          invoice_display_name: adjustment[:invoice_display_name]
        }.compact
      end
      let(:adjusted_subscription_fee) { result.fee }

      # Unlike the draft refresh, the precise amount starts from the rounded cents: 2.5 * 1001 = 2502.5
      it_behaves_like "an adjusted subscription fee",
        precise_amount_for_units: "2502.5",
        omitted_display_name: "Old name",
        display_name_only: {
          units: 1,
          unit_amount_cents: 1001,
          precise_unit_amount: "10.01",
          amount_cents: 1001,
          precise_amount_cents: "1001.4"
        }

      context "when the stored fee has several units" do
        let(:adjustment) { {units: 3} }
        let(:stored_fee_attributes) do
          {
            invoice_display_name: "Old name",
            units: 5,
            amount_cents: 6173, # 5 * 1234.5 = 6172.5
            precise_amount_cents: BigDecimal("6172.5"),
            unit_amount_cents: 1235, # 1234.5 rounded half up
            precise_unit_amount: BigDecimal("12.345")
          }
        end

        it "multiplies the rounded unit amount of the stored fee, not its exact unit amount nor its total" do
          expect(adjusted_subscription_fee).to have_attributes(
            units: 3,
            unit_amount_cents: 1235,
            precise_unit_amount: BigDecimal("12.35"), # 1235 / 100
            amount_cents: 3705, # 3 * 1235, and not 3 * 1234.5 = 3703.5 rounded to 3704
            precise_amount_cents: 3705 # 3 * 1235
          )
        end

        context "with a null display name" do
          let(:params) { {fee_id: fee_subscription.id, units: 3, invoice_display_name: nil} }

          # The regeneration of a voided invoice clears the name for the same input.
          it "keeps the display name of the stored fee" do
            expect(adjusted_subscription_fee).to have_attributes(invoice_display_name: "Old name", units: 3)
          end
        end
      end
    end
  end

  context "when adjusting fixed charge fees" do
    let_it_be(:add_on, refind: true) { create(:add_on, organization:) }
    let(:fixed_charge) do
      create(
        :fixed_charge,
        plan:,
        add_on:,
        properties: {amount: "25"}
      )
    end

    let(:fixed_charge_fee) do
      create(
        :fixed_charge_fee,
        invoice:,
        subscription:,
        fixed_charge:,
        precise_unit_amount: 25.00,
        units: 8
      )
    end

    context "when adjusting invoice display name only" do
      let(:params) do
        {
          fee_id: fixed_charge_fee.id,
          invoice_display_name: "Adjusted fixed charge",
          # Service expects to always receive units in params when adjusting fees
          units: 8
        }
      end

      it "returns adjusted fee with updated display name" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          invoice_display_name: "Adjusted fixed charge",
          units: 8.0,
          precise_unit_amount: 25.00
        )
      end
    end

    context "when adjusting units only" do
      let(:params) do
        {
          fee_id: fixed_charge_fee.id,
          units: 12,
          invoice_display_name: "Adjusted units"
        }
      end

      it "returns adjusted fee with new units" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          units: 12.0,
          invoice_display_name: "Adjusted units"
        )
      end
    end

    context "when adjusting units and unit amount" do
      let(:params) do
        {
          fee_id: fixed_charge_fee.id,
          units: 20,
          unit_precise_amount: 18.5,
          invoice_display_name: "Adjusted amount"
        }
      end

      it "returns adjusted fee with new units and amount" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          fixed_charge:,
          invoiceable: fixed_charge,
          units: 20.0,
          unit_amount_cents: 1850,
          precise_unit_amount: 18.5,
          invoice_display_name: "Adjusted amount"
        )
      end
    end

    context "when creating empty fee for fixed charge" do
      let(:params) do
        {
          invoice_subscription_id: subscription.id,
          fixed_charge_id: fixed_charge.id,
          units: 5,
          unit_precise_amount: 30.0
        }
      end

      it "returns a new fee" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          fixed_charge:,
          invoiceable: fixed_charge,
          fee_type: "fixed_charge",
          units: 5.0,
          unit_amount_cents: 3000,
          precise_unit_amount: 30.0
        )
      end

      it "sets fixed charge boundaries in properties" do
        invoice_subscription = invoice.invoice_subscriptions.find_by(subscription_id: subscription.id)

        expect(invoice_subscription.fixed_charges_from_datetime).to be_present
        expect(invoice_subscription.fixed_charges_to_datetime).to be_present

        expect(result.fee.properties).to eq(
          "timestamp" => invoice_subscription.timestamp.iso8601(3),
          "fixed_charges_from_datetime" => invoice_subscription.fixed_charges_from_datetime.iso8601(3),
          "fixed_charges_to_datetime" => invoice_subscription.fixed_charges_to_datetime.iso8601(3)
        )
      end
    end

    context "when fixed_charge does not exist" do
      let(:params) do
        {
          invoice_subscription_id: subscription.id,
          fixed_charge_id: "invalid_id",
          units: 5
        }
      end

      it "returns not found error" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("fixed_charge_not_found")
      end
    end

    context "with presentation_breakdowns" do
      before do
        create(:presentation_breakdown, fee: fixed_charge_fee, presentation_by: {"region" => "eu"}, units: 5)
        create(:presentation_breakdown, fee: fixed_charge_fee, presentation_by: {"region" => "us"}, units: 3)
      end

      context "when adjusting units" do
        let(:params) { {fee_id: fixed_charge_fee.id, units: 12} }

        it "returns a fee without presentation_breakdowns" do
          expect(result.fee.presentation_breakdowns).to be_empty
        end
      end

      context "when keeping units the same" do
        let(:params) { {fee_id: fixed_charge_fee.id, units: 8} }

        it "returns the fee without presentation_breakdowns" do
          expect(fixed_charge_fee.units).to eq(result.fee.units)
          expect(result.fee.presentation_breakdowns).to be_empty
        end
      end
    end
  end

  context "when adjusting charge fees" do
    let_it_be(:billable_metric, refind: true) { create(:billable_metric, organization:) }
    let(:charge) { create(:standard_charge, billable_metric:, plan:) }
    let(:charge_fee) do
      create(
        :charge_fee,
        invoice:,
        subscription:,
        charge:,
        precise_unit_amount: 15.00,
        units: 5
      )
    end

    context "when adjusting units only" do
      let(:params) do
        {
          fee_id: charge_fee.id,
          units: 8,
          invoice_display_name: "Adjusted charge"
        }
      end

      it "returns adjusted fee with new units" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          charge:,
          invoiceable: charge,
          fee_type: "charge",
          units: 8.0,
          invoice_display_name: "Adjusted charge"
        )
      end
    end

    context "when adjusting units and amount" do
      let(:params) do
        {
          fee_id: charge_fee.id,
          units: 10,
          unit_precise_amount: 20.5
        }
      end

      it "returns adjusted fee with new units and amount" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          charge:,
          invoiceable: charge,
          fee_type: "charge",
          units: 10.0,
          unit_amount_cents: 2050,
          precise_unit_amount: 20.5
        )
      end
    end

    context "when charge has invalid model for unit adjustment" do
      let(:charge) { create(:percentage_charge, plan:) }
      let(:params) do
        {
          fee_id: charge_fee.id,
          units: 10
        }
      end

      it "returns validation error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:charge]).to eq(["invalid_charge_model"])
      end
    end

    context "when charge has invalid model but adjusting amount" do
      let(:charge) { create(:percentage_charge, plan:) }
      let(:params) do
        {
          fee_id: charge_fee.id,
          units: 10,
          unit_precise_amount: 15.5
        }
      end

      it "returns success" do
        expect(result).to be_success
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          charge:,
          invoiceable: charge,
          fee_type: "charge",
          units: 10.0,
          unit_amount_cents: 1550,
          precise_unit_amount: 15.5
        )
      end
    end

    context "when creating empty fee for a charge" do
      let(:params) do
        {
          invoice_subscription_id: subscription.id,
          charge_id: charge.id,
          units: 5,
          unit_precise_amount: 30.0
        }
      end

      it "returns a new fee" do
        expect(result.fee).to be_a(Fee)
        expect(result.fee).not_to be_persisted
        expect(result.fee).to have_attributes(
          id: String,
          charge:,
          invoiceable: charge,
          fee_type: "charge",
          units: 5.0,
          unit_amount_cents: 3000,
          precise_unit_amount: 30.0
        )
      end

      it "sets charge boundaries in properties" do
        invoice_subscription = invoice.invoice_subscriptions.find_by(subscription_id: subscription.id)

        expect(invoice_subscription.charges_from_datetime).to be_present
        expect(invoice_subscription.charges_to_datetime).to be_present

        expect(result.fee.properties).to eq(
          "timestamp" => invoice_subscription.timestamp.iso8601(3),
          "charges_from_datetime" => invoice_subscription.charges_from_datetime.iso8601(3),
          "charges_to_datetime" => invoice_subscription.charges_to_datetime.iso8601(3)
        )
      end
    end

    context "when charge does not exist" do
      let(:params) do
        {
          invoice_subscription_id: subscription.id,
          charge_id: "invalid_id",
          units: 5
        }
      end

      it "returns not found error" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("charge_not_found")
      end
    end

    context "with presentation_breakdowns" do
      let(:charge) do
        create(
          :standard_charge,
          billable_metric:,
          plan:,
          properties: {amount: "10", presentation_group_keys: [{value: "department"}]}
        )
      end
      let(:charge_fee) do
        create(:charge_fee, invoice:, subscription:, charge:, precise_unit_amount: 10.00, units: 5)
      end

      before do
        create(:presentation_breakdown, fee: charge_fee, presentation_by: {"department" => "eng"}, units: 3)
        create(:presentation_breakdown, fee: charge_fee, presentation_by: {"department" => "sales"}, units: 2)
      end

      context "when adjusting units" do
        let(:params) { {fee_id: charge_fee.id, units: 8} }

        it "returns a fee without presentation_breakdowns" do
          expect(result.fee.presentation_breakdowns).to be_empty
        end
      end

      context "when keeping units the same" do
        let(:params) { {fee_id: charge_fee.id, units: 5} }

        it "returns the fee without presentation_breakdowns" do
          expect(charge_fee.units).to eq(result.fee.units)
          expect(result.fee.presentation_breakdowns).to be_empty
        end
      end
    end
  end
end
