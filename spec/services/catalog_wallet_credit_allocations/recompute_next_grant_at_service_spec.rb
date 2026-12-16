# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::RecomputeNextGrantAtService do
  subject(:result) { described_class.call(credit_allocation:, floor:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract_traits) { [] }
  let(:contract_attributes) { {} }
  let(:contract) do
    create(:contract, *contract_traits, organization:, customer:, started_at: Time.utc(2026, 1, 1), **contract_attributes)
  end
  let(:product) { create(:product, organization:) }
  let(:rate_card_traits) { [] }
  let(:rate_card_attributes) { {} }
  let(:rate_card) { create(:rate_card, *rate_card_traits, organization:, product:, **rate_card_attributes) }
  let(:effective_date) { Date.new(2026, 1, 1) }
  let(:billing_anchor_date) { Date.new(2026, 1, 1) }
  let(:billing_scope) { "cycle" }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, billing_anchor_date:, billing_scope:)
  end
  let(:rates) { [{effective_from: Time.utc(2026, 1, 1)}] }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
  let(:source_product) { product }
  let(:billing_cycles) { nil }
  let(:stored) { nil }
  let(:floor) { nil }
  let(:credit_allocation) do
    create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product: source_product, billing_cycles:,
      next_grant_at: stored)
  end

  def grant(source_cycle_started_at, *traits)
    create(:catalog_wallet_transaction, :billing_cycle_grant, *traits, organization:, catalog_wallet:,
      credit_allocation:, source_cycle_started_at:)
  end

  around { |example| travel_to(Time.utc(2026, 4, 15)) { example.run } }

  before do
    contract_rate_card
    rates.each { create(:rate_card_rate, organization:, rate_card:, **it) }
  end

  context "without grant or stored date" do
    it "catches up from the card's first cycle start" do
      expect(result).to be_success
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end

    context "with a customer ahead of UTC" do
      let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo") }
      let(:rates) { [{effective_from: Time.utc(2025, 12, 31, 15)}] }

      it "catches up from the card's first cycle start, before the contract start" do
        expect(result).to be_success
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2025, 12, 31, 15))
      end
    end
  end

  context "with a floor" do
    let(:floor) { Time.utc(2026, 3, 15) }

    it "starts at the first cycle start at or after the floor" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end

    context "with a stored date" do
      let(:stored) { Time.utc(2026, 2, 1) }

      it "starts at the stored date" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
      end
    end

    context "with a grant" do
      before { grant(Time.utc(2026, 1, 1)) }

      it "starts at the first cycle start at or after the floor" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
      end
    end
  end

  context "with an exclusive bound" do
    subject(:result) { described_class.call(credit_allocation:, after:) }

    let(:after) { Time.utc(2026, 3, 1) }

    context "with a failed grant at the stored date" do
      let(:stored) { Time.utc(2026, 3, 1) }

      before { grant(Time.utc(2026, 3, 1), :failed) }

      it "starts at the cycle after the bound" do
        expect(result).to be_success
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
      end
    end

    context "with cycles passed at the billing_cycles limit" do
      let(:billing_cycles) { 2 }
      let(:stored) { Time.utc(2026, 3, 1) }
      let(:after) { Time.utc(2026, 4, 15) }

      before do
        grant(Time.utc(2026, 1, 1))
        grant(Time.utc(2026, 2, 1))
      end

      it "starts at the first priced cycle start after the bound" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end
    end

    context "with a bound at a cycle start" do
      let(:stored) { Time.utc(2026, 4, 1) }
      let(:after) { Time.utc(2026, 4, 1) }

      it "skips that cycle start" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end
    end

    context "with a bound before the last grant" do
      let(:after) { Time.utc(2026, 1, 1) }

      before { grant(Time.utc(2026, 3, 1)) }

      it "starts at the cycle after the last grant" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
      end
    end

    context "with a stored date after the bound" do
      let(:stored) { Time.utc(2026, 6, 1) }

      it "keeps the stored date" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 6, 1))
      end
    end

    context "with a floor after the bound" do
      subject(:result) { described_class.call(credit_allocation:, floor:, after:) }

      let(:floor) { Time.utc(2026, 3, 15) }
      let(:after) { Time.utc(2026, 1, 1) }

      it "starts at the floor" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
      end
    end
  end

  context "with a grant of another credit allocation on the wallet" do
    let(:other_credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product: create(:product, organization:))
    end

    before do
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet:,
        credit_allocation: other_credit_allocation, source_cycle_started_at: Time.utc(2026, 3, 1))
    end

    it "ignores it" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "with cycles passed at the billing_cycles limit" do
    let(:billing_cycles) { 3 }
    let(:stored) { Time.utc(2026, 6, 1) }

    before do
      [1, 2, 3].each { grant(Time.utc(2026, it, 1)) }
    end

    it "keeps the stored date rather than reopening the passed cycles" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 6, 1))
    end

    context "with a floor before a passed cycle" do
      let(:floor) { Time.utc(2026, 3, 31, 23, 59) }

      it "starts at the first cycle start after now" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
      end
    end
  end

  context "with a rate change adding cycle starts at the billing_cycles limit" do
    subject(:result) { described_class.call(credit_allocation:, floor:, timestamp:) }

    let(:timestamp) { Time.utc(2026, 4, 1, 10, 5) }
    let(:billing_cycles) { 2 }
    let(:stored) { Time.utc(2026, 7, 1) }
    let(:floor) { Time.utc(2026, 4, 1, 10) }
    let(:rates) do
      [
        {effective_from: Time.utc(2026, 1, 1), billing_interval_count: 3},
        {effective_from: Time.utc(2026, 4, 1)}
      ]
    end

    before do
      grant(Time.utc(2026, 1, 1))
      grant(Time.utc(2026, 4, 1))
    end

    it "starts at the first cycle start after the timestamp" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end
  end

  context "with a settled grant" do
    before { grant(Time.utc(2026, 3, 1)) }

    it "starts at the cycle after the last grant" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end
  end

  context "with a pending grant" do
    before { grant(Time.utc(2026, 3, 1), :pending) }

    it "counts it" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end
  end

  context "with a failed grant" do
    before { grant(Time.utc(2026, 3, 1), :failed) }

    it "ignores it" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "with a filter card of the same product" do
    let(:product_filter) { create(:product_filter, organization:, product:) }
    let(:filter_rate_card) { create(:rate_card, organization:, product:, product_filter:) }

    before do
      create(:contract_rate_card, organization:, contract:, rate_card: filter_rate_card,
        effective_date: Date.new(2026, 2, 15), billing_anchor_date: Date.new(2026, 2, 15))
      create(:rate_card_rate, organization:, rate_card: filter_rate_card, effective_from: Time.utc(2026, 2, 15))
      grant(Time.utc(2026, 3, 1))
    end

    it "reads the product's unfiltered card" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end

    context "with a product filter credit allocation" do
      let(:credit_allocation) do
        create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product: nil, product_filter:,
          next_grant_at: stored)
      end

      it "reads its filter's card" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 15))
      end
    end
  end

  context "without a card for the credit allocation's slice" do
    let(:source_product) { create(:product, organization:) }
    let(:stored) { Time.utc(2026, 2, 1) }

    it "clears the date" do
      result

      expect(credit_allocation.reload.next_grant_at).to be_nil
    end

    context "with a card for that product on another contract of the customer" do
      let(:contract_attributes) { {ended_at: Time.utc(2026, 12, 31)} }
      let(:other_contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
      let(:other_rate_card) { create(:rate_card, organization:, product: source_product) }

      before do
        create(:contract_rate_card, organization:, contract: other_contract, rate_card: other_rate_card,
          effective_date:, billing_anchor_date:, billing_scope:)
        create(:rate_card_rate, organization:, rate_card: other_rate_card, effective_from: Time.utc(2026, 1, 1))
      end

      it "clears the date" do
        result

        expect(credit_allocation.reload.next_grant_at).to be_nil
      end
    end
  end

  context "with a card without rate" do
    let(:rates) { [] }
    let(:stored) { Time.utc(2026, 2, 1) }

    it "clears the date" do
      expect(result).to be_success
      expect(credit_allocation.reload.next_grant_at).to be_nil
    end
  end

  context "with a stored date later than a cycle the rate now prices" do
    let(:rates) { [{effective_from: Time.utc(2026, 4, 20)}] }
    let(:stored) { Time.utc(2026, 6, 1) }
    let(:floor) { Time.utc(2026, 4, 15) }

    it "moves the date back to that cycle" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 1))
    end
  end

  context "with a first rate starting mid-cycle" do
    let(:rates) { [{effective_from: Time.utc(2026, 1, 15)}] }

    it "starts at the following cycle start" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  context "with a rate change splitting a cycle" do
    let(:rates) { [{effective_from: Time.utc(2026, 1, 1)}, {effective_from: Time.utc(2026, 2, 10)}] }
    let(:floor) { Time.utc(2026, 2, 5) }

    it "starts at the next cycle start" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1))
    end

    context "with the segment billing scope" do
      let(:billing_scope) { "segment" }

      it "skips the split instant" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1))
      end
    end
  end

  context "with a later rate of another interval" do
    let(:rates) do
      [
        {effective_from: Time.utc(2026, 1, 1)},
        {effective_from: Time.utc(2026, 3, 15), billing_interval_unit: "week"}
      ]
    end

    before { grant(Time.utc(2026, 3, 1)) }

    it "starts at the first cycle of the new interval" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end

    context "with a grant on the first weekly cycle" do
      before { grant(Time.utc(2026, 4, 1)) }

      it "starts at the next weekly cycle" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 8))
      end
    end
  end

  context "with a short first cycle" do
    let(:effective_date) { Date.new(2026, 1, 15) }
    let(:billing_anchor_date) { Date.new(2026, 2, 1) }

    it "starts at the short cycle" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 15))
    end

    context "with a grant on the short cycle" do
      before { grant(Time.utc(2026, 1, 15)) }

      it "starts at the first anchored cycle" do
        result

        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
      end
    end
  end

  context "with a card without periodic billing action" do
    let(:rate_card_traits) { [:advance] }
    let(:rate_card_attributes) { {display_on_invoice: false} }

    before { grant(Time.utc(2026, 3, 1)) }

    it "computes the next cycle start like any other card" do
      expect(contract_rate_card.periodic_billing_action).to be_nil

      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end
  end

  %i[draft pending canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract_traits) { [status] }
      let(:stored) { Time.utc(2026, 2, 1) }

      it "clears the date" do
        result

        expect(credit_allocation.reload.next_grant_at).to be_nil
      end
    end
  end

  context "when the contract ends in the future" do
    let(:contract_attributes) { {ended_at: Time.utc(2026, 5, 10)} }

    before { grant(Time.utc(2026, 5, 1)) }

    it "sets the contract end" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 5, 10))
    end

    context "with a card starting after the contract end" do
      let(:contract_attributes) { {ended_at: Time.utc(2026, 6, 1)} }
      let(:effective_date) { Date.new(2026, 7, 1) }
      let(:billing_anchor_date) { Date.new(2026, 7, 1) }

      it "sets the contract end" do
        expect(result).to be_success
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 6, 1))
      end
    end
  end

  context "when the contract ends now" do
    let(:contract_attributes) { {ended_at: Time.utc(2026, 4, 15)} }

    before { grant(Time.utc(2026, 4, 1)) }

    it "clears the date" do
      result

      expect(credit_allocation.reload.next_grant_at).to be_nil
    end
  end

  context "when the contract ended in the past" do
    let(:contract_attributes) { {ended_at: Time.utc(2026, 3, 10)} }

    before { grant(Time.utc(2026, 3, 1)) }

    it "clears the date" do
      result

      expect(credit_allocation.reload.next_grant_at).to be_nil
    end
  end

  context "when the contract is terminated" do
    let(:contract_traits) { [:terminated] }
    let(:contract_attributes) { {terminated_at: Time.utc(2026, 4, 10)} }

    before { grant(Time.utc(2026, 3, 1)) }

    it "keeps the cycle started before the termination" do
      result

      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 4, 1))
    end

    context "with every cycle granted" do
      before { grant(Time.utc(2026, 4, 1)) }

      it "clears the date" do
        result

        expect(credit_allocation.reload.next_grant_at).to be_nil
      end
    end

    context "with a card starting after the termination" do
      let(:effective_date) { Date.new(2026, 5, 1) }
      let(:billing_anchor_date) { Date.new(2026, 5, 1) }
      let(:stored) { Time.utc(2026, 5, 1) }

      it "clears the date" do
        expect(result).to be_success
        expect(credit_allocation.reload.next_grant_at).to be_nil
      end
    end
  end

  context "with an ongoing_balance credit allocation" do
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, :ongoing_balance, catalog_wallet:, organization:,
        next_grant_at: Time.utc(2026, 2, 1))
    end

    it "leaves the credit allocation untouched" do
      expect(result).to be_success
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  describe "the write" do
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, code: "monthly_grant",
        credit_amount_cents: 5_000, next_grant_at: stored, updated_at: Time.utc(2026, 1, 2))
    end

    it "exposes the credit allocation" do
      expect(result.credit_allocation).to be(credit_allocation)
    end

    it "creates no version", versioning: true do
      credit_allocation

      expect { result }.not_to change { credit_allocation.versions.count }
    end

    it "changes only next_grant_at and updated_at" do
      result

      expect(credit_allocation.reload).to have_attributes(
        next_grant_at: Time.utc(2026, 1, 1), updated_at: Time.current,
        credit_amount_cents: 5_000, code: "monthly_grant"
      )
    end

    context "when the date is unchanged" do
      let(:stored) { Time.utc(2026, 1, 1) }

      before { allow(credit_allocation).to receive(:update!) }

      it "writes nothing" do
        expect(result).to be_success
        expect(credit_allocation).not_to have_received(:update!)
      end
    end
  end

  context "with an invalid billing schedule" do
    let(:stored) { Time.utc(2026, 2, 1) }
    let(:broken_override) do
      build(:rate_override, organization:, billing_interval_unit: "week", billing_interval_count: 0)
        .tap { it.save!(validate: false) }
    end

    before do
      create(:rate_phase, organization:, plan_rate_card: nil, contract_rate_card:, position: 1, code: "broken",
        billing_interval_cycle_count: 2, rate_override: broken_override)
    end

    it "fails without touching the credit allocation" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("invalid_billing_schedule")
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  context "with a credit allocation that no longer validates" do
    let(:credit_allocation) do
      build(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, priority: 0)
        .tap { it.save!(validate: false) }
    end

    it "fails without storing a date" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(priority: ["value_is_invalid"])
      expect(credit_allocation.reload.next_grant_at).to be_nil
    end
  end
end
