# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::BillingPeriodFilters::EventMatchingService do
  subject(:service_result) { described_class.call(target_filter:, event:) }

  let(:organization) { create(:organization) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:charge) { create(:standard_charge, billable_metric:) }
  let(:target_filter) { Events::BillingPeriodFilters::FilterTarget.from_charge(charge:) }
  let(:payment_method) { create(:billable_metric_filter, billable_metric:, key: "payment_method", values: %i[card transfer]) }
  let(:card_type) { create(:billable_metric_filter, billable_metric:, key: "card_type", values: %i[credit debit]) }
  let(:event) do
    create(
      :event,
      organization_id: organization.id,
      code: billable_metric.code,
      properties: {"payment_method" => "card", "card_type" => "credit"}
    )
  end

  let(:broad_filter) { create(:charge_filter, charge:) }
  let(:specific_filter) { create(:charge_filter, charge:) }

  before do
    create(:charge_filter_value, values: ["card"], billable_metric_filter: payment_method, charge_filter: broad_filter)
    create(:charge_filter_value, values: ["card"], billable_metric_filter: payment_method, charge_filter: specific_filter)
    create(:charge_filter_value, values: ["credit"], billable_metric_filter: card_type, charge_filter: specific_filter)
  end

  it "returns matching filters and selects the most specific one" do
    expect(service_result.matching_filters).to match_array([broad_filter, specific_filter])
    expect(service_result.filter).to eq(specific_filter)
  end

  context "with filters on as many keys" do
    let(:event) do
      create(:event, organization_id: organization.id, code: billable_metric.code, properties: {"payment_method" => "card"})
    end

    let(:older_filter) { create(:charge_filter, charge:, created_at: 2.days.ago) }
    let(:newer_filter) { create(:charge_filter, charge:, created_at: 1.day.ago) }

    before do
      broad_filter.values.destroy_all
      specific_filter.values.destroy_all
      broad_filter.discard!
      specific_filter.discard!
    end

    context "when the older filter allows all values" do
      before do
        create(:charge_filter_value, values: [ChargeFilterValue::ALL_FILTER_VALUES], billable_metric_filter: payment_method, charge_filter: older_filter)
        create(:charge_filter_value, values: ["card"], billable_metric_filter: payment_method, charge_filter: newer_filter)
      end

      it "selects the filter allowing fewer values" do
        expect(service_result.matching_filters).to match_array([older_filter, newer_filter])
        expect(service_result.filter).to eq(newer_filter)
      end
    end

    context "when both filters allow as many values" do
      before do
        create(:charge_filter_value, values: ["card"], billable_metric_filter: payment_method, charge_filter: newer_filter)
        create(:charge_filter_value, values: ["card"], billable_metric_filter: payment_method, charge_filter: older_filter)
      end

      it "selects the oldest filter" do
        expect(service_result.filter).to eq(older_filter)
      end
    end

    context "when a filter has no values" do
      before { older_filter }

      it "does not match it" do
        expect(service_result.matching_filters).to be_empty
        expect(service_result.filter).to be_nil
      end
    end
  end

  context "with a BillingSegment target" do
    let(:contract) { create(:contract, organization:, external_id: "contract_external_id") }
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
    let(:billing_segment) do
      create(
        :billing_segment,
        organization:,
        customer: contract.customer,
        contract:,
        contract_rate_card:,
        rate_card_rate:
      )
    end
    let(:target_filter) { Events::BillingPeriodFilters::FilterTarget.from_billing_segment(billing_segment:) }
    let(:event) do
      create(
        :event,
        organization_id: organization.id,
        code: billable_metric.code,
        properties: {"payment_method" => "card"}
      )
    end
    let(:product_filter) { create(:product_filter, organization:, product:) }

    before do
      create(:product_filter_value, value: nil, billable_metric_filter: payment_method, product_filter:)
    end

    it "expands a nil product filter value to the configured values" do
      expect(service_result.matching_filters).to eq([product_filter])
      expect(service_result.filter).to eq(product_filter)
    end

    context "when the filter also allows one of the configured values explicitly" do
      before { create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter:) }

      it "matches the filter once" do
        expect(product_filter.reload.to_h_with_all_values).to eq({"payment_method" => %w[card transfer card]})
        expect(service_result.matching_filters).to eq([product_filter])
      end
    end

    context "when segments of two contracts share a preloaded product and price different filters" do
      let(:card_filter) { create(:product_filter, organization:, product:) }
      let(:other_contract) { create(:contract, organization:, customer: contract.customer) }
      let(:other_contract_rate_card) { create(:contract_rate_card, organization:, contract: other_contract, rate_card:) }
      let(:other_billing_segment) do
        create(
          :billing_segment,
          organization:,
          customer: contract.customer,
          contract: other_contract,
          contract_rate_card: other_contract_rate_card,
          rate_card_rate:
        )
      end
      let(:segments) do
        cards = ContractRateCard.where(id: [contract_rate_card.id, other_contract_rate_card.id])
          .includes(product: {filters: {values: :billable_metric_filter}}).index_by(&:id)

        [billing_segment, other_billing_segment].each { it.contract_rate_card = cards.fetch(it.contract_rate_card_id) }
      end

      before do
        create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter: card_filter)
        [[contract, card_filter], [other_contract, product_filter]].each do |priced_contract, priced_filter|
          priced_rate_card = create(:rate_card, organization:, product:, product_filter: priced_filter)
          create(:rate_card_rate, organization:, rate_card: priced_rate_card, effective_from: Time.utc(2026, 1, 1))
          create(:contract_rate_card, organization:, contract: priced_contract, rate_card: priced_rate_card)
        end
        allow(Events::BillingPeriodFilters::FilterIndex).to receive(:new).and_call_original
      end

      it "picks each contract's priced filter from one index" do
        filters = segments.map do |segment|
          target_filter = Events::BillingPeriodFilters::FilterTarget.from_billing_segment(billing_segment: segment)
          described_class.call(target_filter:, event:).filter
        end

        expect(segments.map { it.contract_rate_card.product }.uniq(&:object_id).size).to eq(1)
        expect(filters).to eq([card_filter, product_filter])
        expect(Events::BillingPeriodFilters::FilterIndex).to have_received(:new).once
      end
    end

    context "with a newer filter allowing fewer values" do
      let(:card_filter) { create(:product_filter, organization:, product:, created_at: 1.day.from_now) }

      before do
        create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter: card_filter)
      end

      it "selects the filter allowing fewer values" do
        expect(service_result.matching_filters).to eq([product_filter, card_filter])
        expect(service_result.filter).to eq(card_filter)
      end
    end

    context "when matching filters allow equal values and have the same creation time" do
      let(:created_at) { 2.days.ago }
      let(:first_filter) { create(:product_filter, organization:, product:, created_at:) }
      let(:second_filter) { create(:product_filter, organization:, product:, created_at:) }

      before do
        product_filter.values.destroy_all
        create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter: first_filter)
        create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter: second_filter)
        product.association(:filters).target = [first_filter, second_filter].sort_by(&:id).reverse
        product.association(:filters).loaded!
      end

      it "selects by id instead of loading order" do
        expect(service_result.filter).to eq([first_filter, second_filter].min_by(&:id))
      end
    end

    context "when only a lower-ranked filter is priced on the contract" do
      let(:card_filter) { create(:product_filter, organization:, product:) }

      before do
        create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter: card_filter)
        priced_rate_card = create(:rate_card, organization:, product:, product_filter:)
        create(:rate_card_rate, organization:, rate_card: priced_rate_card, effective_from: Time.utc(2026, 1, 1))
        create(:contract_rate_card, organization:, contract:, rate_card: priced_rate_card)
      end

      it "selects the priced filter" do
        expect(service_result.matching_filters).to eq([product_filter, card_filter])
        expect(service_result.filter).to eq(product_filter)
      end
    end

    context "when a card starts to price a lower-ranked filter during the segment" do
      let(:billing_segment) do
        build(:billing_segment, organization:, customer: contract.customer, contract:, contract_rate_card:, rate_card_rate:,
          cycle_started_at: Time.utc(2026, 10, 1))
      end
      let(:card_filter) { create(:product_filter, organization:, product:) }
      let(:event) do
        create(:event, organization_id: organization.id, code: billable_metric.code, timestamp:,
          properties: {"payment_method" => "card"})
      end
      let(:timestamp) { Time.utc(2026, 10, 9, 23, 59) }

      before do
        create(:product_filter_value, value: "card", billable_metric_filter: payment_method, product_filter: card_filter)
        priced_rate_card = create(:rate_card, organization:, product:, product_filter:)
        create(:rate_card_rate, organization:, rate_card: priced_rate_card, effective_from: Time.utc(2026, 1, 1))
        create(:contract_rate_card, organization:, contract:, rate_card: priced_rate_card, effective_date: Date.new(2026, 10, 10))
      end

      it "selects the higher-ranked filter for an event before the card starts" do
        expect(service_result.filter).to eq(card_filter)
      end

      context "when the event happens once the card has started" do
        let(:timestamp) { Time.utc(2026, 10, 10) }

        it "selects the priced filter" do
          expect(service_result.filter).to eq(product_filter)
        end
      end

      context "with a recurring metric" do
        let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

        it "selects the filter priced by the segment's end" do
          expect(service_result.filter).to eq(product_filter)
        end
      end
    end

    context "when a filter has no values" do
      let(:empty_filter) { create(:product_filter, organization:, product:) }

      before { empty_filter }

      it "does not match the empty filter" do
        expect(service_result.matching_filters).to eq([product_filter])
        expect(service_result.filter).to eq(product_filter)
      end
    end

    ["virtual_card", nil, ""].each do |value|
      context "when the event value is #{value.inspect}" do
        before { event.properties = {"payment_method" => value} }

        it "does not match the product filter" do
          expect(service_result.matching_filters).to be_empty
          expect(service_result.filter).to be_nil
        end
      end
    end

    context "when the event does not carry the key" do
      let(:event) do
        create(
          :event,
          organization_id: organization.id,
          code: billable_metric.code,
          properties: {"card_type" => "credit"}
        )
      end

      it "does not match the product filter" do
        expect(service_result.matching_filters).to be_empty
        expect(service_result.filter).to be_nil
      end
    end
  end

  context "with a Charge target using ALL_FILTER_VALUES" do
    before do
      broad_filter.values.destroy_all
      specific_filter.values.destroy_all
      specific_filter.discard!

      create(
        :charge_filter_value,
        values: [ChargeFilterValue::ALL_FILTER_VALUES],
        billable_metric_filter: payment_method,
        charge_filter: broad_filter
      )
    end

    it "keeps matching defined billable metric filter values" do
      expect(service_result.matching_filters).to eq([broad_filter])
      expect(service_result.filter).to eq(broad_filter)
    end

    context "when the event value is outside the defined billable metric filter values" do
      let(:event) do
        create(
          :event,
          organization_id: organization.id,
          code: billable_metric.code,
          properties: {"payment_method" => "cash"}
        )
      end

      it "does not treat the charge filter as a nil-value wildcard" do
        expect(service_result.matching_filters).to be_empty
        expect(service_result.filter).to be_nil
      end
    end
  end
end
