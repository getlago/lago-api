# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::EstimateInstant::PayInAdvanceService do
  subject { described_class.new(organization:, params:) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let(:billable_metric) { create(:sum_billable_metric, organization:) }
  let(:charge) { create(:percentage_charge, :pay_in_advance, plan:, billable_metric:, properties: {rate: "0.1", fixed_amount: "0"}) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) do
    create(
      :subscription,
      customer:,
      plan:,
      started_at: 1.year.ago
    )
  end
  let(:params) do
    {
      organization_id:,
      code:,
      transaction_id:,
      external_customer_id:,
      external_subscription_id:,
      timestamp:,
      properties:
    }
  end
  let(:transaction_id) { SecureRandom.uuid }
  let(:properties) { nil }
  let(:code) { billable_metric&.code }
  let(:external_customer_id) { customer&.external_id }
  let(:external_subscription_id) { subscription&.external_id }
  let(:organization_id) { organization.id }
  let(:timestamp) { Time.current.to_i.to_s }
  let(:currency) { subscription.plan.amount.currency }

  let_it_be(:plan, refind: true) { create(:plan, organization:) }

  before { charge }

  describe "#call" do
    it "returns a list of fees" do
      result = subject.call

      expect(result).to be_success
      expect(result.fees.count).to eq(1)

      fee = result.fees.first
      expect(fee).to be_a(Hash)
      expect(fee).to include(
        pay_in_advance: true,
        invoiceable: charge.invoiceable,
        events_count: 1,
        progressive_billing_credit_amount_cents: 0,
        event_transaction_id: transaction_id
      )
    end

    context "when setting event properties" do
      let(:properties) { {billable_metric.field_name => 500} }

      it "calculates the fee correctly" do
        result = subject.call

        expect(result).to be_success
        expect(result.fees.count).to eq(1)

        fee = result.fees.first
        expect(fee[:amount_cents]).to eq(50)
        expect(fee[:units]).to eq(500)
      end

      context "when billable metric aggregation does not support field name" do
        let(:billable_metric) { create(:billable_metric, organization:) }
        let(:charge) { create(:percentage_charge, :pay_in_advance, plan:, billable_metric:, properties: {rate: "10", fixed_amount: "0"}) }
        let(:properties) { {} }

        it "calculates the fee correctly" do
          result = subject.call

          expect(result).to be_success
          expect(result.fees.count).to eq(1)

          fee = result.fees.first
          expect(fee[:amount_cents]).to eq(10)
          expect(fee[:units]).to eq(1)
        end
      end
    end

    context "when charge is standard charge" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "10"}) }

      it "returns a list of fees" do
        result = subject.call

        expect(result).to be_success
        expect(result.fees.count).to eq(1)

        fee = result.fees.first
        expect(fee).to be_a(Hash)
        expect(fee).to include(
          pay_in_advance: true,
          invoiceable: charge.invoiceable,
          events_count: 1,
          progressive_billing_credit_amount_cents: 0,
          event_transaction_id: transaction_id
        )
      end

      context "when setting event properties" do
        let(:properties) { {billable_metric.field_name => 500} }

        it "calculates the fee correctly" do
          result = subject.call

          expect(result).to be_success
          expect(result.fees.count).to eq(1)

          fee = result.fees.first
          expect(fee[:amount_cents]).to eq(500000)
        end
      end

      context "when billable metric has an expression configured" do
        let(:billable_metric) { create(:sum_billable_metric, organization:, expression: "event.properties.test * 2") }
        let(:properties) { {"test" => 200} }

        it "calculates evaluates the expression before estimating" do
          result = subject.call

          expect(result).to be_success
          expect(result.fees.count).to eq(1)

          fee = result.fees.first
          expect(fee[:amount_cents]).to eq(400000)
        end
      end
    end

    context "when billable metric has an expression configured" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, expression: "event.properties.test * 2") }
      let(:properties) { {"test" => 200} }

      it "calculates evaluates the expression before estimating" do
        result = subject.call

        expect(result).to be_success
        expect(result.fees.count).to eq(1)

        fee = result.fees.first
        expect(fee[:amount_cents]).to eq(40)
      end
    end

    context "when event code does not match an pay_in_advance charge" do
      let(:charge) { create(:percentage_charge, plan:, billable_metric:) }

      it "fails with a validation error" do
        result = subject.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:code]).to eq(["does_not_match_an_instant_charge"])
      end
    end

    context "when event matches multiple charges" do
      let(:charge2) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:) }

      before { charge2 }

      it "returns a fee per charges" do
        result = subject.call

        expect(result).to be_success
        expect(result.fees.count).to eq(2)
      end
    end

    context "when external subscription is not found" do
      let(:external_subscription_id) { nil }

      it "fails with a not found error" do
        result = subject.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("subscription_not_found")
      end
    end

    context "when the total has a fraction of a cent" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.3325"}) }
      let(:properties) { {billable_metric.field_name => 2} }

      it "derives the unit amount from the rounded total" do
        expect(subject.call.fees.sole).to include(
          units: 2,
          amount_cents: 67, # 2 * 33.25 = 66.5, rounded half up
          total_amount_cents: 67,
          precise_amount: BigDecimal("0.665"),
          precise_total_amount: BigDecimal("0.665"),
          # 67 / 2. The API reference documents this field in cents for an estimate, while a real fee
          # gives it in currency units (0.335).
          precise_unit_amount: BigDecimal("33.5")
        )
      end
    end

    context "with pricing unit on the charge" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "10"}) }
      let(:properties) { {billable_metric.field_name => 1} }
      let(:pricing_unit) { create(:pricing_unit, organization:) }

      before do
        create(
          :applied_pricing_unit,
          organization:,
          pricing_unit:,
          conversion_rate: 0.5,
          pricing_unitable: charge
        )
      end

      # Current behaviour, not a contract: the conversion rate is ignored, while a real pay in advance fee gets
      # 500 cents (10 pricing units * 0.5). A fix changes this example.
      it "returns the pricing unit amount without converting it" do
        expect(subject.call.fees.sole).to include(
          units: 1,
          amount_cents: 1000, # 1 * 10 pricing units, read as 10 EUR
          total_amount_cents: 1000,
          amount_currency: "EUR",
          precise_amount: 10,
          precise_total_amount: 10,
          precise_unit_amount: 1000 # 1000 / 1, in cents
        )
      end
    end

    context "when the event has zero units and the charge a fixed amount" do
      let(:charge) { create(:percentage_charge, :pay_in_advance, plan:, billable_metric:, properties: {rate: "10", fixed_amount: "2"}) }
      let(:properties) { {billable_metric.field_name => 0} }

      # Current behaviour, not a contract: the unit amount divides by zero, while a real pay in advance fee gets 0.
      # A fix changes this example.
      it "returns the fixed amount with an infinite unit amount" do
        expect(subject.call.fees.sole).to include(
          units: 0,
          amount_cents: 200, # 0 * 10% + 2 EUR
          precise_unit_amount: BigDecimal("Infinity")
        )
      end
    end

    context "when the event has zero units and the charge no fixed amount" do
      let(:charge) { create(:percentage_charge, :pay_in_advance, plan:, billable_metric:, properties: {rate: "10", fixed_amount: "0"}) }
      let(:properties) { {billable_metric.field_name => 0} }

      it "returns a zero amount with a zero unit amount" do
        expect(subject.call.fees.sole).to include(
          units: 0,
          amount_cents: 0, # 0 * 10%
          precise_unit_amount: 0 # not 0 / 0, which is NaN
        )
      end
    end

    context "when the event has negative units" do
      let(:properties) { {billable_metric.field_name => -2} }

      # Current behaviour: the units of the event are returned, not the units of the estimate (0).
      it "returns the negative units with a zero amount" do
        expect(subject.call.fees.sole).to include(units: -2, amount_cents: 0, precise_amount: 0, precise_unit_amount: 0)
      end
    end

    context "when compared with the serialized fee" do
      let(:fee) { create(:charge_fee, invoice: nil, subscription:, charge:, pay_in_advance: true) }

      it "has the keys listed here, all known by the serializer" do
        estimate = subject.call.fees.sole
        serialized = V1::FeeSerializer.new(fee).serialize

        # A key added to the estimate is added here too.
        expect(estimate.keys).to match_array(%i[
          lago_id lago_charge_id lago_charge_filter_id lago_invoice_id lago_true_up_fee_id lago_true_up_parent_fee_id
          lago_subscription_id external_subscription_id lago_customer_id external_customer_id item pay_in_advance invoiceable
          amount_cents amount_currency precise_amount precise_total_amount taxes_amount_cents taxes_precise_amount taxes_rate
          total_amount_cents total_amount_currency units description precise_unit_amount precise_coupons_amount_cents
          progressive_billing_credit_amount_cents events_count payment_status created_at succeeded_at failed_at refunded_at
          amount_details event_transaction_id
        ])
        expect(estimate[:item].keys).to match_array(%i[
          type code name description invoice_display_name filters filter_invoice_display_name lago_item_id item_type grouped_by
        ])
        # One direction only: the serializer can have keys that the estimate does not return.
        expect(serialized.keys).to include(*estimate.keys)
        expect(serialized[:item].keys).to include(*estimate[:item].keys)
      end
    end
  end
end
