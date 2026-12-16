# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::MaterializeRateCardsService do
  subject(:result) { described_class.call(contract:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-01")) }

  let(:rate_card) { create(:rate_card, organization:) }
  let(:plan_rate_card_attributes) { {} }

  before do
    create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5, **plan_rate_card_attributes)
  end

  it "materializes one contract rate card per plan rate card" do
    expect { result }.to change(ContractRateCard, :count).by(1)

    card = contract.reload.applied_rate_cards.sole
    expect(card).to have_attributes(rate_card:, billing_scope: "cycle")
    expect(card.terms.sole).to have_attributes(units: 5, effective_date: card.effective_date)
    expect(card.effective_date).to eq(Date.new(2026, 10, 1))
    expect(card.billing_anchor_date).to eq(Date.new(2026, 10, 1))
    expect(card.next_billing_at).to be_nil
    expect(card.rate_phases).to be_empty
    expect(result.contract_rate_cards).to eq([card])
  end

  context "when the contract carries its own billing anchor" do
    let(:contract) do
      create(
        :contract,
        organization:,
        customer:,
        catalog_plan:,
        started_at: Time.zone.parse("2026-10-15"),
        billing_anchor_date: Date.new(2026, 10, 1)
      )
    end

    it "materializes cards on the contract's anchor, not its start date" do
      result

      expect(contract.reload.applied_rate_cards.sole.billing_anchor_date).to eq(Date.new(2026, 10, 1))
    end
  end

  context "when the customer's day differs from UTC at the start instant" do
    let(:customer) { create(:customer, organization:, timezone: "America/Los_Angeles") }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-01T02:00:00Z")) }

    it "materializes on the customer-local day" do
      result

      card = contract.reload.applied_rate_cards.sole
      expect(card.effective_date).to eq(Date.new(2026, 9, 30))
      expect(card.billing_anchor_date).to eq(Date.new(2026, 9, 30))
    end
  end

  describe "billing timezone" do
    let(:billing_entity) { create(:billing_entity, organization:, timezone: "Asia/Tokyo") }
    let(:customer) { create(:customer, organization:, billing_entity:, timezone: "Europe/Paris") }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at:) }
    let(:started_at) { Time.utc(2026, 10, 1, 22, 30) }

    it "derives the new card's dates in the captured customer timezone" do
      expect(result).to be_success

      expect(contract.reload.applied_rate_cards.sole).to have_attributes(
        billing_timezone: "Europe/Paris",
        effective_date: Date.new(2026, 10, 2),
        billing_anchor_date: Date.new(2026, 10, 2)
      )
    end

    context "when the customer has no timezone" do
      let(:customer) { create(:customer, organization:, billing_entity:, timezone: nil) }
      let(:started_at) { Time.utc(2026, 10, 1, 18) }

      it "derives the new card's dates in the captured billing entity timezone" do
        expect(result).to be_success

        expect(contract.reload.applied_rate_cards.sole).to have_attributes(
          billing_timezone: "Asia/Tokyo",
          effective_date: Date.new(2026, 10, 2),
          billing_anchor_date: Date.new(2026, 10, 2)
        )
      end
    end
  end

  describe "rate phases" do
    let(:plan_rate_card) { catalog_plan.applied_rate_cards.sole }
    let(:rate_override) do
      create(:rate_override, organization:, rate_properties: {"amount" => "1.00"}, billing_interval_count: 1, billing_interval_unit: "week", pricing_unit_conversion_rate: 2.5)
    end

    before do
      create(:rate_phase, organization:, plan_rate_card:, code: "intro", position: 1, name: "Intro", billing_interval_cycle_count: 2, rate_override:)
      create(:rate_phase, organization:, plan_rate_card:, code: "regular", position: 2)
    end

    it "copies the plan entry's timeline onto the card" do
      expect { result }.to change(RatePhase, :count).by(2)

      phases = contract.reload.applied_rate_cards.sole.rate_phases
      expect(phases.map { [it.code, it.position, it.name, it.billing_interval_cycle_count] })
        .to eq([["intro", 1, "Intro", 2], ["regular", 2, nil, nil]])
      expect(phases.map(&:plan_rate_card_id)).to all(be_nil)
    end

    it "gives the copied phase its own override" do
      expect { result }.to change(RateOverride, :count).by(1)

      copy = contract.reload.applied_rate_cards.sole.rate_phases.first.rate_override
      expect(copy).not_to eq(rate_override)
      expect(copy).to have_attributes(
        rate_model: rate_override.rate_model,
        rate_properties: rate_override.rate_properties,
        min_amount_cents: rate_override.min_amount_cents,
        billing_interval_count: 1,
        billing_interval_unit: "week",
        pricing_unit_conversion_rate: 2.5
      )
    end

    it "leaves the plan entry untouched" do
      result

      expect(plan_rate_card.rate_phases.map(&:code)).to eq(%w[intro regular])
      expect(plan_rate_card.rate_phases.first.rate_override).to eq(rate_override)
    end

    context "when the plan has several rate cards" do
      let(:other_rate_card) { create(:rate_card, organization:) }
      let(:other_plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card: other_rate_card) }

      before do
        create(:rate_phase, organization:, plan_rate_card: other_plan_rate_card, code: "trial", position: 1, billing_interval_cycle_count: 1)
      end

      it "copies each entry's phases onto its own card" do
        result

        cards = contract.reload.applied_rate_cards.index_by(&:rate_card_id)
        expect(cards.fetch(rate_card.id).rate_phases.map(&:code)).to eq(%w[intro regular])
        expect(cards.fetch(other_rate_card.id).rate_phases.map(&:code)).to eq(%w[trial])
      end
    end
  end

  context "when the contract has no plan" do
    let(:contract) { create(:contract, organization:, customer:, catalog_plan: nil) }

    it "materializes nothing" do
      expect { result }.not_to change(ContractRateCard, :count)
      expect(result.contract_rate_cards).to be_nil
    end
  end

  context "when another contract of the plan is materializing in an open transaction", transaction: false do
    let(:other_contract) do
      create(:contract, organization:, catalog_plan:, customer: create(:customer, organization:), started_at: Time.zone.parse("2026-10-01"))
    end
    let(:plan_rate_card) { catalog_plan.applied_rate_cards.sole }
    let(:materialized) { Queue.new }
    let(:release) { Queue.new }
    let(:holding_transaction) do
      holder = other_contract
      Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          ApplicationRecord.transaction do
            described_class.call!(contract: holder)
            materialized << true
            release.pop
          end
        end
      end
    end

    # After the outer `before`, so the plan already has its rate card to lock.
    before do
      contract
      holding_transaction
      Timeout.timeout(10) { materialized.pop }
    end

    after do
      release << true
      Timeout.timeout(10) { holding_transaction.join }
    end

    it "materializes without waiting for it" do
      materializing = ApplicationRecord.transaction do
        ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
        described_class.call(contract:)
      end

      expect(materializing).to be_success
      expect(contract.reload.applied_rate_cards.sole).to have_attributes(rate_card:)
    end

    it "holds a phase edit on the plan until it commits, then refuses the edit" do
      editor = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          RatePhases::CreateService.call(plan_rate_card:, params: {code: "late", position: 1})
        end
      end
      begin
        Timeout.timeout(10) { sleep(0.01) until lock_waits.positive? }
        expect(editor).to be_alive
      ensure
        release << true
      end
      edit = Timeout.timeout(10) { editor.value }

      expect(edit).to be_failure
      expect(edit.error.messages).to eq(rate_phase: ["plan_locked"])
      expect(plan_rate_card.rate_phases).to be_empty
    end
  end

  context "with a priced metered advance plan rate card" do
    let(:rate_card) { create(:rate_card, :advance, organization:) }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: contract.started_at.beginning_of_day)
    end

    it "materializes the priced metered advance rate card" do
      expect(result).to be_success

      card = contract.reload.applied_rate_cards.sole
      expect(card).to have_attributes(rate_card:)
      expect(result.contract_rate_cards).to eq([card])
      expect(card.next_billing_at).to be_nil
      expect(card.billing_operations).to be_empty
    end
  end

  describe "next_billing_at" do
    subject(:next_billing_at) { result.contract_rate_cards.sole.next_billing_at }

    let(:contract) do
      create(:contract, customer:, catalog_plan:, started_at:, billing_anchor_date: Date.new(2026, 1, 1))
    end
    let(:started_at) { Time.utc(2026, 1, 15, 14, 30) }
    let(:now) { Time.utc(2026, 1, 15, 14, 30) }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 1, 1))
    end

    around { |example| travel_to(now) { example.run } }

    it "waits for the first period to close in arrears" do
      expect(next_billing_at).to eq(Time.utc(2026, 2, 1))
    end

    context "when the rate changes before the first cycle ends" do
      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 23), rate_properties: {"amount" => "20"})
      end

      it "still starts the cycle-scoped clock at the cycle close" do
        expect(next_billing_at).to eq(Time.utc(2026, 2, 1))
      end

      context "when the plan bills by segment" do
        let(:plan_rate_card_attributes) { {billing_scope: "segment"} }

        it "stores the copied scope and starts the clock at the first segment close" do
          expect(result.contract_rate_cards.sole.reload).to have_attributes(
            billing_scope: "segment",
            next_billing_at: Time.utc(2026, 1, 23)
          )
        end
      end
    end

    context "when leaving clock calculation to activation" do
      subject(:result) { described_class.call(contract:, reset_billing_clock: false) }

      let(:other_rate_card) { create(:rate_card, organization:, product: rate_card.product) }

      before do
        create(:plan_rate_card, organization:, catalog_plan:, rate_card: other_rate_card, units: 3)
        create(:rate_card_rate, organization:, rate_card: other_rate_card, effective_from: Time.utc(2025, 1, 1))
      end

      it "keeps the raw contract start on each priced card rather than projecting the first close" do
        expect(result).to be_success

        cards = contract.reload.applied_rate_cards.index_by(&:rate_card_id)
        expect(result.contract_rate_cards).to match_array(cards.values)
        expected_units = {rate_card.id => 5, other_rate_card.id => 3}
        expect(cards.keys).to match_array(expected_units.keys)
        expected_units.each do |rate_card_id, units|
          card = cards.fetch(rate_card_id)
          expect(card).to have_attributes(contract:, organization:, next_billing_at: started_at)
          expect(card.terms.sole).to have_attributes(units:, effective_date: Date.new(2026, 1, 15))
        end
      end
    end

    context "when the plan has 51 priced cards" do
      let(:other_rate_cards) { create_list(:rate_card, 50, organization:, product: rate_card.product) }

      before do
        other_rate_cards.each do |other_rate_card|
          create(:plan_rate_card, organization:, catalog_plan:, rate_card: other_rate_card)
          create(:rate_card_rate, organization:, rate_card: other_rate_card, effective_from: Time.utc(2025, 1, 1))
        end
      end

      it "projects the first close on every card, including those after the first batch" do
        expect(result).to be_success

        cards = contract.reload.applied_rate_cards.index_by(&:rate_card_id)
        expect(result.contract_rate_cards).to match_array(cards.values)
        expected_clocks = [rate_card, *other_rate_cards].map(&:id).index_with(Time.utc(2026, 2, 1))
        expect(cards.transform_values(&:next_billing_at)).to eq(expected_clocks)
      end
    end

    context "when a fixed rate card bills in advance" do
      let(:product) { create(:product, :fixed, organization:) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product:) }

      # Billable as soon as the cycle opens, and the cycle opens at the start of the
      # signing day rather than at 14:30.
      it "bills from the start of the day the card was signed" do
        expect(next_billing_at).to eq(Time.utc(2026, 1, 15))
      end
    end

    # Backdated contracts keep their first outstanding obligation rather than skipping to today.
    context "when the contract is backdated" do
      let(:started_at) { Time.utc(2025, 12, 15) }
      let(:now) { Time.utc(2026, 3, 10, 12, 0) }

      it "starts from the first unpaid period" do
        expect(next_billing_at).to eq(Time.utc(2026, 1, 1))
      end
    end

    # QA plan PH3: the first phase sets the cadence, so seeding the clock on the card's own
    # monthly interval would put the first look a whole month late.
    context "when the first rate phase overrides the interval" do
      before do
        create(
          :rate_phase,
          organization:,
          plan_rate_card: catalog_plan.applied_rate_cards.sole,
          position: 1,
          billing_interval_cycle_count: 2,
          rate_override: create(:rate_override, organization:, billing_interval_count: 1, billing_interval_unit: "week")
        )
      end

      it "seeds the clock on the phase's cadence, not the card's" do
        expect(next_billing_at).to eq(Time.utc(2026, 1, 22))
      end
    end
  end
end
