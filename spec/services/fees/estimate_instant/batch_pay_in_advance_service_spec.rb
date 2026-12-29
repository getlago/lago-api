# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::EstimateInstant::BatchPayInAdvanceService do
  subject { described_class.new(organization:, external_subscription_id:, events:) }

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
  let(:event) do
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
  let(:events) { [event] }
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

  # TODO: these are copied from the non-batch service. does it make sense to creata a shared_example?
  context "with 1 event" do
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

      context "when billable metric does not have field name to run aggregation on" do
        let(:billable_metric) { create(:billable_metric, organization:) }
        let(:charge) { create(:percentage_charge, :pay_in_advance, plan:, billable_metric:, properties: {rate: "10", fixed_amount: "0"}) }
        let(:properties) { {} }

        it "takes the whole event as one unit" do
          result = subject.call

          expect(result).to be_success
          expect(result.fees.count).to eq(1)

          fee = result.fees.first
          expect(fee[:amount_cents]).to eq(10)
          expect(fee[:units]).to eq(1)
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
            precise_unit_amount: BigDecimal("33.5") # 67 / 2, documented in cents for an estimate
          )
        end
      end

      context "when the currency has no decimals" do
        let(:plan) { create(:plan, organization:, amount_currency: "JPY") }
        let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "33.25"}) }
        let(:properties) { {billable_metric.field_name => 2} }

        it "rounds the total to a whole unit of the currency" do
          expect(subject.call.fees.sole).to include(
            amount_cents: 67, # 2 * 33.25 = 66.5 JPY, rounded half up
            precise_unit_amount: BigDecimal("33.5") # 67 / 2
          )
        end
      end

      context "when the billable metric rounds the units" do
        let(:billable_metric) { create(:sum_billable_metric, organization:, rounding_function: "ceil", rounding_precision: 0) }
        let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.3325"}) }
        let(:properties) { {billable_metric.field_name => 2.4} }

        it "prices the rounded units" do
          expect(subject.call.fees.sole).to include(
            units: 3, # 2.4 rounded up
            amount_cents: 100 # 3 * 33.25 = 99.75, rounded half up
          )
        end
      end

      context "with pricing unit on the charge" do
        let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "10"}) }
        let(:properties) { {billable_metric.field_name => 1} }
        let(:pricing_unit) { create(:pricing_unit, organization:) }

        before do
          create(:applied_pricing_unit, organization:, pricing_unit:, conversion_rate: 0.5, pricing_unitable: charge)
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
        let(:charge) { create(:percentage_charge, :pay_in_advance, plan:, billable_metric:, properties: {rate: "10", fixed_amount: "2"}) }
        let(:properties) { {billable_metric.field_name => -2} }

        # Current behaviour: the units of the event are returned, not the units of the estimate (0).
        # Priced like positive units, the event would give 180 cents: -2 * 10% + 2 = 1.80 EUR.
        it "returns the negative units with a zero amount" do
          expect(subject.call.fees.sole).to include(units: -2, amount_cents: 0, precise_amount: 0, precise_unit_amount: 0)
        end
      end
    end
  end

  context "with multiple events" do
    let(:billable_metric2) { create(:sum_billable_metric, organization:) }
    let(:charge2) { create(:standard_charge, :pay_in_advance, plan:, billable_metric: billable_metric2, properties: {amount: "1"}) }
    let(:event2) do
      {
        organization_id:,
        code: billable_metric2.code,
        transaction_id: SecureRandom.uuid,
        external_customer_id:,
        external_subscription_id:,
        timestamp:,
        properties: properties2
      }
    end
    let(:properties2) { nil }
    let(:events) { [event, event2] }

    before { charge2 }

    describe "#call" do
      it "returns a list of fees" do
        result = subject.call

        expect(result).to be_success
        expect(result.fees.count).to eq(2)

        fee1 = result.fees.find { |f| f[:event_transaction_id] == event[:transaction_id] }
        fee2 = result.fees.find { |f| f[:event_transaction_id] == event2[:transaction_id] }
        expect(fee1).to be_a(Hash)
        expect(fee1).to include(
          pay_in_advance: true,
          invoiceable: charge.invoiceable,
          events_count: 1,
          progressive_billing_credit_amount_cents: 0,
          event_transaction_id: transaction_id
        )
        expect(fee2).to be_a(Hash)
        expect(fee2).to include(
          pay_in_advance: true,
          invoiceable: charge.invoiceable,
          events_count: 1,
          progressive_billing_credit_amount_cents: 0,
          event_transaction_id: event2[:transaction_id]
        )
      end
    end

    context "when properties are set" do
      let(:properties) { {billable_metric.field_name => 100} }
      let(:properties2) { {billable_metric2.field_name => 500} }

      it "calculates the fee correctly" do
        result = subject.call

        expect(result).to be_success
        expect(result.fees.count).to eq(2)

        fee1 = result.fees.find { |f| f[:event_transaction_id] == event[:transaction_id] }
        fee2 = result.fees.find { |f| f[:event_transaction_id] == event2[:transaction_id] }
        expect(fee1[:amount_cents]).to eq(10)
        expect(fee2[:amount_cents]).to eq(50000)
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

    context "when several events match the same charge" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.3325"}) }
      let(:events) do
        [
          event.merge(transaction_id: "event-1", properties: {billable_metric.field_name => 2}),
          event.merge(transaction_id: "event-2", properties: {billable_metric.field_name => 10}),
          event.merge(transaction_id: "event-3", properties: {billable_metric.field_name => 1})
        ]
      end

      it "estimates and rounds each event alone, in the order of the events" do
        fees = subject.call.fees.map do |fee|
          fee.values_at(:event_transaction_id, :units, :precise_amount, :amount_cents, :precise_unit_amount)
        end

        # The fees add up to 433 cents. One rounding over the batch gives 432 (13 * 33.25 = 432.25).
        expect(fees).to eq(
          [
            ["event-1", 2, BigDecimal("0.665"), 67, BigDecimal("33.5")], # 66.5 rounded half up, 67 / 2
            ["event-2", 10, BigDecimal("3.325"), 333, BigDecimal("33.3")], # 332.5 rounded half up, 333 / 10
            ["event-3", 1, BigDecimal("0.3325"), 33, 33] # 33.25 rounded down, 33 / 1
          ]
        )
      end
    end

    context "when the charge has a free event" do
      let(:charge) do
        create(
          :percentage_charge,
          :pay_in_advance,
          plan:,
          billable_metric:,
          properties: {rate: "2.5", fixed_amount: "2", free_units_per_events: 1}
        )
      end
      let(:events) do
        [
          event.merge(transaction_id: "event-1", properties: {billable_metric.field_name => 5}),
          event.merge(transaction_id: "event-2", properties: {billable_metric.field_name => 10})
        ]
      end

      # Current behaviour: the free event is ignored, while the real fee of a first event is 0.
      it "charges every event" do
        fees = subject.call.fees.map { |fee| fee.values_at(:event_transaction_id, :amount_cents, :precise_unit_amount) }

        expect(fees).to eq(
          [
            ["event-1", 213, BigDecimal("42.6")], # 5 * 2.5% + 2 = 2.125 EUR, rounded half up, 213 / 5
            ["event-2", 225, BigDecimal("22.5")] # 10 * 2.5% + 2 = 2.25 EUR, 225 / 10
          ]
        )
      end
    end

    context "when the events match different filters of a charge" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.3325"}) }
      let(:charge_filter) { create(:charge_filter, charge:, properties: {amount: "0.1125"}) }
      let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[europe asia]) }
      let(:events) do
        [
          event.merge(transaction_id: "event-1", properties: {billable_metric.field_name => 1, "region" => "europe"}),
          event.merge(transaction_id: "event-2", properties: {billable_metric.field_name => 2, "region" => "asia"}),
          event.merge(transaction_id: "event-3", properties: {billable_metric.field_name => 10, "region" => "europe"})
        ]
      end

      before { create(:charge_filter_value, charge_filter:, billable_metric_filter: region, values: ["europe"]) }

      it "uses the price of the filter for the matching events only" do
        fees = subject.call.fees.map do |fee|
          fee.values_at(:event_transaction_id, :lago_charge_filter_id, :amount_cents, :precise_unit_amount)
        end

        expect(fees).to eq(
          [
            ["event-1", charge_filter.id, 11, 11], # 1 * 11.25
            ["event-2", nil, 67, BigDecimal("33.5")], # 2 * 33.25 = 66.5, rounded half up, 67 / 2
            ["event-3", charge_filter.id, 113, BigDecimal("11.3")] # 10 * 11.25 = 112.5, rounded half up, 113 / 10
          ]
        )
      end
    end

    context "when each event matches two charges" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.3325"}) }
      let(:charge2) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.1125"}) }
      let(:events) do
        [
          event.merge(transaction_id: "event-1", properties: {billable_metric.field_name => 1}),
          event.merge(transaction_id: "event-2", properties: {billable_metric.field_name => 2})
        ]
      end

      it "returns the fees of the first event, then those of the second" do
        fees = subject.call.fees

        expect(fees.pluck(:event_transaction_id)).to eq(%w[event-1 event-1 event-2 event-2])
        # The order of the charges of one event is not defined.
        expect(fees.map { |fee| fee.values_at(:event_transaction_id, :lago_charge_id, :amount_cents) }).to contain_exactly(
          ["event-1", charge.id, 33], # 1 * 33.25
          ["event-1", charge2.id, 11], # 1 * 11.25
          ["event-2", charge.id, 67], # 2 * 33.25 = 66.5, rounded half up
          ["event-2", charge2.id, 23] # 2 * 11.25 = 22.5, rounded half up
        )
      end

      context "when the expression reads the field it computes" do
        let(:billable_metric) { create(:sum_billable_metric, organization:, expression: "event.properties.item_id * 2") }

        # Current behaviour, not a contract: the expression runs once per charge on the same event, so the second
        # charge gets the units doubled twice. A stored event is computed once. A fix changes this example.
        it "applies the expression again for the second charge, without a change to the next event" do
          units = subject.call.fees.map { |fee| fee.values_at(:event_transaction_id, :units) }

          expect(units).to contain_exactly(
            ["event-1", 2], # 1 * 2
            ["event-1", 4], # 1 * 2 * 2
            ["event-2", 4], # 2 * 2
            ["event-2", 8] # 2 * 2 * 2
          )
        end
      end
    end

    context "when an event matches no charge" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "0.3325"}) }
      let(:unknown_event) { event.merge(transaction_id: "event-1", code: "unknown_code") }
      let(:events) do
        [unknown_event, event.merge(transaction_id: "event-2", properties: {billable_metric.field_name => 2})]
      end

      it "drops the event and estimates the next one" do
        fees = subject.call.fees.map { |fee| fee.values_at(:event_transaction_id, :amount_cents) }

        expect(fees).to eq([["event-2", 67]]) # 2 * 33.25 = 66.5, rounded half up
      end

      context "when it is the only event" do
        let(:events) { [unknown_event] }

        # Current behaviour: the estimate of a single event fails with a validation error for the same input.
        it "succeeds without fees" do
          result = subject.call

          expect(result).to be_success
          expect(result.fees).to eq([])
        end
      end
    end
  end
end
