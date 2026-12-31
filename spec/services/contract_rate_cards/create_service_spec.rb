# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::CreateService do
  subject(:result) { described_class.call(contract:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let_it_be(:rate_card) { create(:rate_card, organization:, currency: "EUR") }

  let(:catalog_plan) { nil }
  let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }
  let(:params) { {rate_card_code: rate_card.code, units: "10"} }

  it "attaches the rate card with a default terminal phase" do
    expect(result).to be_success

    card = result.contract_rate_card
    expect(card.contract).to eq(contract)
    expect(card.rate_card).to eq(rate_card)
    expect(card.terms.sole).to have_attributes(units: 10, effective_date: card.effective_date)
    expect(card.effective_date).to eq(contract.started_at.in_time_zone(customer.applicable_timezone).to_date)
    expect(card.billing_anchor_date).to eq(contract.effective_billing_anchor_date)
    expect(card.next_billing_at).to be_nil
    expect(card.billing_scope).to eq("cycle")
    expect(card.rate_phases.sole.code).to eq("default")
  end

  describe "billing timezone" do
    let(:billing_entity) { create(:billing_entity, organization:, timezone: "Asia/Tokyo") }
    let(:customer) { create(:customer, organization:, billing_entity:, currency: "EUR", timezone: "Europe/Paris") }
    let(:contract) { create(:contract, :pending, organization:, customer:, started_at:) }
    let(:started_at) { Time.utc(2026, 10, 1, 22, 30) }

    it "derives the new card's dates in the captured customer timezone" do
      expect(result).to be_success
      expect(result.contract_rate_card.reload).to have_attributes(
        billing_timezone: "Europe/Paris",
        effective_date: Date.new(2026, 10, 2),
        billing_anchor_date: Date.new(2026, 10, 2)
      )
    end

    context "when the customer has no timezone" do
      let(:customer) { create(:customer, organization:, billing_entity:, currency: "EUR", timezone: nil) }
      let(:started_at) { Time.utc(2026, 10, 1, 18) }

      it "derives the new card's dates in the captured billing entity timezone" do
        expect(result).to be_success
        expect(result.contract_rate_card.reload).to have_attributes(
          billing_timezone: "Asia/Tokyo",
          effective_date: Date.new(2026, 10, 2),
          billing_anchor_date: Date.new(2026, 10, 2)
        )
      end
    end
  end

  context "when the rate card has a price" do
    let(:contract) do
      create(
        :contract, :pending, organization:, customer:, catalog_plan:,
        started_at: Time.utc(2026, 1, 15, 14, 30),
        billing_anchor_date: Date.new(2026, 1, 1)
      )
    end

    around { |example| travel_to(Time.utc(2026, 1, 1)) { example.run } }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 1, 1))
    end

    it "sets the clock to the first priced arrears obligation" do
      expect(result).to be_success
      expect(result.contract_rate_card.next_billing_at).to eq(Time.utc(2026, 2, 1))
      expect(result.contract_rate_card.billing_operations).to be_empty
    end

    context "when the first phase sets a weekly interval" do
      let(:params) do
        super().merge(rate_phases: [
          {code: "ramp", position: 1, billing_interval_cycle_count: 3,
           rate_override: {rate_model: "standard", rate_properties: {amount: "2"}, billing_interval_count: 1, billing_interval_unit: "week"}},
          {code: "steady", position: 2}
        ])
      end

      it "uses the saved phase to set the arrears clock" do
        expect(result).to be_success
        expect(result.contract_rate_card.reload).to have_attributes(
          billing_anchor_date: Date.new(2026, 1, 1),
          next_billing_at: Time.utc(2026, 1, 22) # The first weekly period starts on January 15.
        )
      end
    end
  end

  context "when billing_scope is explicitly nil" do
    let(:params) { super().merge(billing_scope: nil) }

    it "uses cycle billing and keeps the other supplied attributes" do
      expect(result).to be_success
      expect(result.contract_rate_card.billing_scope).to eq("cycle")
      expect(result.contract_rate_card.terms.sole.units).to eq(10)
    end
  end

  context "when units are omitted" do
    let(:params) { {rate_card_code: rate_card.code} }

    it "does not create a units row" do
      expect(result.contract_rate_card.terms).to be_empty
    end
  end

  context "when units are explicitly nil" do
    let(:params) { {rate_card_code: rate_card.code, units: nil} }

    it "does not create a units row" do
      expect(result.contract_rate_card.terms).to be_empty
    end
  end

  context "when units are zero" do
    let(:params) { {rate_card_code: rate_card.code, units: "0"} }

    it "persists the zero quantity" do
      expect(result.contract_rate_card.terms.sole.units).to eq(0)
    end
  end

  context "when units are negative" do
    let(:params) { {rate_card_code: rate_card.code, units: "-1"} }

    it "fails on units and rolls back the card and its phases" do
      expect { result }.not_to change(ContractRateCard, :count)
      expect(result.error.messages[:units]).to be_present
    end
  end

  context "when units are non-numeric" do
    let(:params) { {rate_card_code: rate_card.code, units: "not-a-number"} }

    it "fails with a units validation error" do
      expect(result).not_to be_success
      expect(result.error.messages[:units]).to be_present
    end
  end

  it "publishes one contract_rate_card.created pair after creating its phase" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
      expect(args).to eq(["contract_rate_card.created", result.contract_rate_card])
    end

    card = result.contract_rate_card
    expect(Utils::ActivityLog).to have_produced("contract_rate_card.created").with(card).after_commit
    expect(Utils::ActivityLog).not_to have_produced("contract_rate_card.updated")
  end

  context "when a billing_anchor_date is provided" do
    let(:params) { super().merge(billing_anchor_date: "2026-03-01") }

    it "uses it over the contract anchor" do
      expect(result.contract_rate_card.billing_anchor_date).to eq(Date.new(2026, 3, 1))
    end
  end

  context "when the billing_anchor_date is malformed" do
    let(:params) { super().merge(billing_anchor_date: "not-a-date") }

    it "fails with an invalid value error" do
      expect(result).not_to be_success
      expect(result.error.messages[:billing_anchor_date]).to eq(["value_is_invalid"])
    end
  end

  context "when rate_phases are provided" do
    let(:params) do
      super().merge(rate_phases: [
        {code: "ramp", position: 1, billing_interval_cycle_count: 3},
        {code: "steady", position: 2}
      ])
    end

    it "materializes the provided sequence" do
      expect(result).to be_success
      expect(result.contract_rate_card.rate_phases.order(:position).map(&:code)).to eq(%w[ramp steady])
    end

    it "emits only the owning card pair for nested phase creation" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times
      expect(Utils::ActivityLog).to have_produced("contract_rate_card.created").with(result.contract_rate_card).after_commit
      expect(Utils::ActivityLog).not_to have_produced("contract_rate_card.updated")
    end
  end

  context "with a priced metered advance rate card" do
    let(:rate_card) { create(:rate_card, :advance, organization:, currency: "EUR") }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: contract.started_at.beginning_of_day)
    end

    it "attaches the priced metered advance rate card" do
      expect(result).to be_success
      expect(result.contract_rate_card).to be_persisted
      expect(result.contract_rate_card).to have_attributes(contract:, rate_card:)
      expect(result.contract_rate_card.next_billing_at).to be_nil
      expect(result.contract_rate_card.billing_operations).to be_empty
    end
  end

  context "when a plan-less contract waiting for its first card has ended" do
    let(:contract) do
      create(:contract, :pending, organization:, customer:, catalog_plan: nil, started_at: 1.month.ago, ended_at:)
    end
    let(:ended_at) { 1.minute.ago }

    it "refuses the card, which would start and bill the ended contract" do
      expect(result.error.messages).to eq(ended_at: ["already_ended"])
      expect(contract.applied_rate_cards).to be_empty
    end

    context "when its end is still ahead" do
      let(:ended_at) { 1.day.from_now }

      it "attaches the card" do
        expect(result).to be_success
      end
    end
  end

  context "when the contract is locked (active)" do
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }

    it "fails with a contract_locked error" do
      expect(result).not_to be_success
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
    end
  end

  context "when the rate card does not exist" do
    let(:params) { {rate_card_code: "unknown"} }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("rate_card")
    end
  end

  context "when the contract stores another currency than its customer's" do
    let(:contract) { create(:contract, :pending, organization:, customer:, currency: "USD") }

    it "accepts only cards in the contract's currency" do
      usd_card = create(:rate_card, organization:, currency: "USD")

      expect(described_class.call(contract:, params: {rate_card_code: usd_card.code})).to be_success
      expect(described_class.call(contract:, params: {rate_card_code: rate_card.code}).error.messages)
        .to eq(currency: ["currency_does_not_match"])
    end
  end

  context "when the contract's currency changed since it was loaded" do
    let(:contract) { create(:contract, :pending, organization:, customer:, currency: "EUR") }

    before { Contract.find(contract.id).update!(currency: "USD") }

    it "compares the card with the current currency" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
      expect(contract.applied_rate_cards.reload).to be_empty
    end
  end

  context "when the card currency does not match the contract currency" do
    let(:rate_card) { create(:rate_card, organization:, currency: "USD") }

    it "fails with a currency mismatch error" do
      expect(result).not_to be_success
      expect(result.error.messages[:currency]).to eq(["currency_does_not_match"])
    end
  end

  context "when the contract prices through a plan" do
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }

    it "matches the currency against the plan" do
      expect(result).to be_success
    end
  end

  context "when the product slice is already priced" do
    before { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, currency: "EUR", product: rate_card.product)) }

    it "fails with a product_already_priced error" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_card]).to eq(["product_already_priced"])
    end
  end
end
