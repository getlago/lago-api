# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::InitFromAdjustedChargeFeeService do
  subject(:init_service) { described_class.new(adjusted_fee:, boundaries:, properties:) }

  let(:subscription) do
    create(
      :subscription,
      status: :active,
      started_at: DateTime.parse("2022-03-15")
    )
  end
  let(:billing_entity) { organization.default_billing_entity }
  let(:invoice) { create(:invoice, status: :draft) }
  let(:invoice_subscription) { create(:invoice_subscription, invoice:, subscription:) }
  let(:charge) do
    create(
      :standard_charge,
      plan: subscription.plan,
      billable_metric:,
      properties: {
        amount: "23.45",
        amount_currency: "EUR"
      }
    )
  end
  let(:properties) { charge.properties }
  let(:boundaries) do
    {
      charges_from_datetime: subscription.started_at.beginning_of_day,
      charges_to_datetime: subscription.started_at.end_of_month.end_of_day
    }
  end
  let(:adjusted_fee) do
    create(
      :adjusted_fee,
      invoice:,
      subscription:,
      charge:,
      properties: {},
      fee_type: :charge,
      adjusted_units: true,
      adjusted_amount: false,
      units: 7
    )
  end

  let_it_be(:organization) { create_default(:organization) }

  let_it_be(:billable_metric) { create(:billable_metric, aggregation_type: "count_agg") }

  before do
    invoice_subscription
  end

  context "with adjusted units" do
    context "when adjusted fee's charge has pricing unit associated" do
      before do
        create(
          :applied_pricing_unit,
          pricing_unitable: charge,
          pricing_unit: create(:pricing_unit, organization:),
          conversion_rate: 10
        )
      end

      it "initializes a fee" do
        result = init_service.call

        expect(result).to be_success
        expect(result.fee).to be_a(Fee)
        expect(result.fee).to have_attributes(
          id: nil,
          organization_id: organization.id,
          billing_entity_id: billing_entity.id,
          invoice:,
          subscription:,
          charge:,
          amount_cents: 164150,
          precise_amount_cents: 164150,
          taxes_precise_amount_cents: 0.0,
          amount_currency: invoice.currency,
          units: 7,
          unit_amount_cents: 23450,
          precise_unit_amount: 234.5,
          events_count: 0,
          payment_status: "pending",
          pricing_unit_usage: PricingUnitUsage
        )

        expect(result.fee.pricing_unit_usage).to have_attributes(
          amount_cents: 16415,
          precise_amount_cents: 16415,
          unit_amount_cents: 2345,
          precise_unit_amount: 23.45,
          conversion_rate: 10
        )
      end

      context "when the amounts have a fraction of a cent" do
        let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, properties: {amount: "0.336"}) }
        let(:adjusted_fee) do
          create(:adjusted_fee, invoice:, subscription:, charge:, fee_type: :charge, adjusted_units: true, adjusted_amount: false, units: "0.3125")
        end

        it "converts the rounded total and the truncated unit amount of the pricing unit" do
          fee = init_service.call.fee

          expect(fee.pricing_unit_usage).to have_attributes(
            amount_cents: 11, # 0.3125 * 33.6 = 10.5, rounded half up
            precise_amount_cents: BigDecimal("10.5"),
            unit_amount_cents: 33, # 33.6 truncated by the integer column
            precise_unit_amount: BigDecimal("0.336")
          )
          expect(fee).to have_attributes(
            amount_cents: 110, # 11 * 10
            precise_amount_cents: 110, # 11 * 10, from the rounded total and not 10.5 * 10
            unit_amount_cents: 330, # 33 * 10, from the truncated unit amount
            precise_unit_amount: BigDecimal("3.3")
          )
        end
      end
    end

    context "when adjusted fee's charge has no pricing unit associated" do
      it "initializes a fee" do
        result = init_service.call

        expect(result).to be_success
        expect(result.fee).to be_a(Fee)
        expect(result.fee).to have_attributes(
          id: nil,
          organization_id: organization.id,
          billing_entity_id: billing_entity.id,
          invoice:,
          subscription:,
          charge:,
          amount_cents: 16415,
          precise_amount_cents: 16415,
          taxes_precise_amount_cents: 0.0,
          amount_currency: invoice.currency,
          units: 7,
          unit_amount_cents: 2345,
          precise_unit_amount: 23.45,
          events_count: 0,
          payment_status: "pending",
          pricing_unit_usage: nil
        )
      end

      context "when the amounts have a fraction of a cent" do
        let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, properties: {amount: "0.336"}) }
        let(:adjusted_fee) do
          create(:adjusted_fee, invoice:, subscription:, charge:, fee_type: :charge, adjusted_units: true, adjusted_amount: false, units: "0.3125")
        end

        it "rounds the total and truncates the unit amount" do
          expect(init_service.call.fee).to have_attributes(
            units: BigDecimal("0.3125"),
            amount_cents: 11, # 0.3125 * 33.6 = 10.5, rounded half up
            precise_amount_cents: BigDecimal("10.5"),
            unit_amount_cents: 33, # 33.6 truncated by the integer column
            precise_unit_amount: BigDecimal("0.336")
          )
        end
      end

      context "when the currency has no subunit" do
        let(:invoice) { create(:invoice, status: :draft, currency: "JPY") }
        let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:, properties: {amount: "0.336"}) }
        let(:adjusted_fee) do
          create(:adjusted_fee, invoice:, subscription:, charge:, fee_type: :charge, adjusted_units: true, adjusted_amount: false, units: 8)
        end

        it "rounds the total to the currency exponent" do
          expect(init_service.call.fee).to have_attributes(
            amount_currency: "JPY",
            amount_cents: 3, # 8 * 0.336 = 2.688, rounded to the yen
            precise_amount_cents: BigDecimal("2.688"),
            unit_amount_cents: 0, # 0.336 truncated by the integer column
            precise_unit_amount: BigDecimal("0.336")
          )
        end
      end

      context "when the given properties differ from those of the charge" do
        let(:properties) { {"amount" => "10"} }

        it "applies the given properties" do
          expect(init_service.call.fee).to have_attributes(amount_cents: 7000, unit_amount_cents: 1000) # 7 * 10.00, not 7 * 23.45
        end
      end

      context "when the charge is paid in advance and not invoiceable" do
        let(:charge) { create(:standard_charge, :pay_in_advance, plan: subscription.plan, billable_metric:, invoiceable: false) }

        # Current behaviour: the adjusted fee is not flagged, while a regular fee of the same charge has the flag set.
        it "initializes a fee without the pay in advance flag" do
          expect(init_service.call.fee).to have_attributes(charge:, pay_in_advance: false)
        end
      end

      context "when the charge is dynamic" do
        let(:charge) { create(:dynamic_charge, plan: subscription.plan, billable_metric: create(:sum_billable_metric, organization:)) }

        # A dynamic price comes from the events, and an adjustment has none.
        it "keeps the units with a zero amount" do
          expect(init_service.call.fee).to have_attributes(
            units: 7,
            amount_cents: 0,
            precise_amount_cents: 0,
            unit_amount_cents: 0,
            precise_unit_amount: 0
          )
        end
      end
    end
  end

  context "with adjusted amount" do
    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        invoice:,
        subscription:,
        charge:,
        properties:,
        fee_type: :charge,
        adjusted_units: false,
        adjusted_amount: true,
        units: 4,
        unit_amount_cents: 200,
        unit_precise_amount_cents: 200.0
      )
    end

    context "when adjusted fee's charge has pricing unit associated" do
      before do
        create(
          :applied_pricing_unit,
          pricing_unitable: charge,
          pricing_unit: create(:pricing_unit, organization:),
          conversion_rate: 0.5
        )
      end

      it "initializes a fee" do
        result = init_service.call

        expect(result).to be_success
        expect(result.fee).to be_a(Fee)
        expect(result.fee).to have_attributes(
          id: nil,
          invoice:,
          charge:,
          amount_cents: 400,
          precise_amount_cents: 400.0,
          taxes_precise_amount_cents: 0.0,
          amount_currency: invoice.currency,
          units: 4,
          unit_amount_cents: 100,
          precise_unit_amount: 1,
          events_count: 0,
          payment_status: "pending",
          pricing_unit_usage: PricingUnitUsage
        )

        expect(result.fee.pricing_unit_usage).to have_attributes(
          amount_cents: 800,
          precise_amount_cents: 800.0,
          unit_amount_cents: 200,
          precise_unit_amount: 2.00,
          conversion_rate: 0.5
        )
      end

      context "when the amounts have a fraction of a cent" do
        let(:adjusted_fee) do
          create(:adjusted_fee, invoice:, subscription:, charge:, fee_type: :charge, adjusted_amount: true, units: 3, unit_precise_amount_cents: "33.5")
        end

        it "truncates the unit amount of the pricing unit" do
          fee = init_service.call.fee

          expect(fee.pricing_unit_usage).to have_attributes(
            amount_cents: 101, # 3 * 33.5 = 100.5, rounded half up
            precise_amount_cents: BigDecimal("100.5"),
            unit_amount_cents: 33, # 33.5 truncated, while the branch without pricing unit rounds it to 34
            precise_unit_amount: BigDecimal("0.335")
          )
          expect(fee).to have_attributes(
            amount_cents: 51, # 101 * 0.5 = 50.5, rounded half up
            precise_amount_cents: BigDecimal("50.5"),
            unit_amount_cents: 16, # 33 * 0.5 = 16.5, truncated
            precise_unit_amount: BigDecimal("0.165")
          )
        end
      end
    end

    context "when adjusted fee's charge has no pricing unit associated" do
      it "initializes a fee" do
        result = init_service.call

        expect(result).to be_success
        expect(result.fee).to be_a(Fee)
        expect(result.fee).to have_attributes(
          id: nil,
          invoice:,
          charge:,
          amount_cents: 800,
          precise_amount_cents: 800.0,
          taxes_precise_amount_cents: 0.0,
          amount_currency: invoice.currency,
          units: 4,
          unit_amount_cents: 200,
          precise_unit_amount: 2,
          events_count: 0,
          payment_status: "pending"
        )
      end

      context "when units are 0" do
        let(:adjusted_fee) do
          create(
            :adjusted_fee,
            invoice:,
            subscription:,
            charge:,
            properties:,
            fee_type: :charge,
            adjusted_units: false,
            adjusted_amount: true,
            units: 0,
            unit_amount_cents: 0,
            unit_precise_amount_cents: 0.0
          )
        end

        it "initializes a fee" do
          result = init_service.call

          expect(result).to be_success
          expect(result.fee).to be_a(Fee)
          expect(result.fee).to have_attributes(
            id: nil,
            invoice:,
            charge:,
            amount_cents: 0,
            precise_amount_cents: 0.0,
            taxes_precise_amount_cents: 0.0,
            amount_currency: invoice.currency,
            units: 0,
            unit_amount_cents: 0,
            precise_unit_amount: 0,
            events_count: 0,
            payment_status: "pending"
          )
        end
      end

      context "when the amounts have a fraction of a cent" do
        let(:adjusted_fee) do
          create(:adjusted_fee, invoice:, subscription:, charge:, fee_type: :charge, adjusted_amount: true, units: 3, unit_precise_amount_cents: "33.5")
        end

        it "rounds the total and the unit amount" do
          expect(init_service.call.fee).to have_attributes(
            amount_cents: 101, # 3 * 33.5 = 100.5, rounded half up, not 3 * 34
            precise_amount_cents: BigDecimal("100.5"),
            unit_amount_cents: 34, # 33.5 rounded half up, while adjusted units truncate it
            precise_unit_amount: BigDecimal("0.335")
          )
        end
      end
    end
  end

  context "with a discarded charge filter" do
    let(:charge_filter) { create(:charge_filter, charge:) }
    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        invoice:,
        subscription:,
        charge:,
        charge_filter:,
        fee_type: :charge,
        adjusted_units: true,
        adjusted_amount: false,
        units: 7
      )
    end

    before do
      adjusted_fee
      charge_filter.discard!
      adjusted_fee.reload # drops the loaded charge and filter
    end

    it "initializes a fee without the filter" do
      expect(init_service.call.fee).to have_attributes(charge_id: charge.id, charge_filter_id: nil, amount_cents: 16415) # 7 * 2345
    end

    context "when the invoice replaces a voided one and the charge is discarded too" do
      let(:invoice) { create(:invoice, status: :draft, voided_invoice_id: create(:invoice, :voided).id) }

      before do
        charge.discard!
        adjusted_fee.reload
      end

      it "initializes a fee with the discarded charge and filter" do
        expect(init_service.call.fee).to have_attributes(
          charge_id: charge.id,
          charge_filter_id: charge_filter.id,
          amount_cents: 16415 # 7 * 2345
        )
      end
    end
  end

  context "with a graduated charge" do
    let(:charge) do
      create(
        :graduated_charge,
        plan: subscription.plan,
        billable_metric:,
        properties: {
          graduated_ranges: [
            {from_value: 0, to_value: 10, per_unit_amount: "1", flat_amount: "5"},
            {from_value: 11, to_value: nil, per_unit_amount: "0.5", flat_amount: "10"}
          ]
        }
      )
    end
    let(:adjusted_fee) do
      create(
        :adjusted_fee,
        invoice:,
        subscription:,
        charge:,
        fee_type: :charge,
        adjusted_units: true,
        adjusted_amount: false,
        units: 15,
        grouped_by: {"cloud" => "aws"},
        invoice_display_name: "Adjusted name"
      )
    end

    it "initializes a fee with the amount details and the attributes of the adjusted fee" do
      expect(init_service.call.fee).to have_attributes(
        fee_type: "charge",
        invoiceable_type: "Charge",
        invoiceable: charge,
        charge_filter_id: nil,
        invoice_display_name: "Adjusted name",
        grouped_by: {"cloud" => "aws"},
        units: 15,
        total_aggregated_units: 15,
        taxes_amount_cents: 0,
        amount_cents: 2750, # 5 + (10 * 1) + 10 + (5 * 0.5) = 27.50
        properties: {
          "charges_from_datetime" => "2022-03-15T00:00:00.000Z",
          "charges_to_datetime" => "2022-03-31T23:59:59.999Z"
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
          invoice:,
          subscription:,
          charge:,
          fee_type: :charge,
          adjusted_amount: true,
          units: 15,
          unit_precise_amount_cents: 200,
          grouped_by: {"cloud" => "aws"},
          invoice_display_name: "Adjusted name"
        )
      end

      it "ignores the charge model and keeps the attributes of the adjusted fee" do
        expect(init_service.call.fee).to have_attributes(
          invoice_display_name: "Adjusted name",
          grouped_by: {"cloud" => "aws"},
          amount_cents: 3000, # 15 * 200
          properties: {
            "charges_from_datetime" => "2022-03-15T00:00:00.000Z",
            "charges_to_datetime" => "2022-03-31T23:59:59.999Z"
          },
          amount_details: {}
        )
      end
    end
  end

  # Current behavior: only an invoice regenerated from a voided one falls back to the discarded charge.
  context "with a discarded charge on an invoice that replaces no voided one" do
    before do
      adjusted_fee
      charge.discard!
      adjusted_fee.reload # drops the loaded charge
    end

    it "raises an error" do
      expect { init_service.call }.to raise_error(NoMethodError, /dynamic\?/)
    end

    context "when the amount is adjusted" do
      let(:adjusted_fee) do
        create(:adjusted_fee, invoice:, subscription:, charge:, fee_type: :charge, adjusted_amount: true, units: 4, unit_precise_amount_cents: 200)
      end

      it "raises an error" do
        expect { init_service.call }.to raise_error(NoMethodError, /applied_pricing_unit/)
      end
    end
  end

  context "with charge model error" do
    let(:error_result) do
      ChargeModels::StandardService::Result.new.tap do |result|
        result.service_failure!(code: "error", message: "message")
      end
    end

    let(:charge_model_instance) { instance_double(ChargeModels::StandardService) }

    it "returns an error" do
      allow(ChargeModels::StandardService).to receive(:new).and_return(charge_model_instance)
      allow(charge_model_instance).to receive(:apply).and_return(error_result)

      result = init_service.call
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ServiceFailure)
      expect(result.error.code).to eq("error")
      expect(result.error.error_message).to eq("message")
      expect(result.fee).to be_nil
    end
  end
end
