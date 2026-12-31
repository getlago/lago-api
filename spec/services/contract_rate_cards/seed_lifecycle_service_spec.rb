# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::SeedLifecycleService do
  subject(:result) { described_class.call(contract_rate_card:, billing_anchor_date:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-11-15")) }
  let(:contract_rate_card) do
    create(
      :contract_rate_card,
      organization:,
      contract:,
      effective_date: Date.new(2026, 10, 1),
      billing_anchor_date: Date.new(2026, 10, 1)
    )
  end
  let(:unit) do
    create(:contract_rate_card_term, organization:, contract_rate_card:, units: 12, effective_date: contract_rate_card.effective_date)
  end
  let(:billing_anchor_date) { nil }

  around { |example| travel_to(Time.zone.parse("2026-09-30T12:00:00Z")) { example.run } }

  it "starts the card with its contract" do
    unit

    expect(result).to be_success
    expect(contract_rate_card.reload).to have_attributes(
      effective_date: Date.new(2026, 11, 15),
      billing_anchor_date: Date.new(2026, 11, 15)
    )
    expect(unit.reload).to have_attributes(units: 12, effective_date: Date.new(2026, 11, 15))
  end

  context "with a later-dated unit" do
    let(:later_unit) { create(:contract_rate_card_term, organization:, contract_rate_card:, units: 25, effective_date: Date.new(2026, 12, 1)) }

    before do
      unit
      later_unit
    end

    it "moves only the initial unit row when reseeding the card date" do
      expect(result).to be_success

      expect(contract_rate_card.terms.order(:effective_date).pluck(:effective_date, :units)).to eq([
        [Date.new(2026, 11, 15), 12],
        [Date.new(2026, 12, 1), 25]
      ])
      expect(later_unit.reload.effective_date).to eq(Date.new(2026, 12, 1))
    end

    context "when the terms are already loaded" do
      before { contract_rate_card.terms.load }

      it "moves only the initial term in memory and in the database" do
        expect(result).to be_success

        expect(contract_rate_card.terms.map { [it.effective_date, it.units] }).to eq([
          [Date.new(2026, 11, 15), 12],
          [Date.new(2026, 12, 1), 25]
        ])
        expect(unit.reload.effective_date).to eq(Date.new(2026, 11, 15))
        expect(later_unit.reload.effective_date).to eq(Date.new(2026, 12, 1))
      end
    end
  end

  context "when a later unit already has the new card date" do
    let(:later_unit) { create(:contract_rate_card_term, organization:, contract_rate_card:, units: 25, effective_date: Date.new(2026, 11, 15)) }

    before do
      unit
      later_unit
    end

    it "returns a validation failure and rolls back both date changes" do
      expect(result).to be_failure
      expect(contract_rate_card.reload.effective_date).to eq(Date.new(2026, 10, 1))
      expect(unit.reload.effective_date).to eq(Date.new(2026, 10, 1))
      expect(later_unit.reload.effective_date).to eq(Date.new(2026, 11, 15))
    end
  end

  context "when reseeding only the billing anchor" do
    let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-10-01")) }
    let(:billing_anchor_date) { Date.new(2026, 10, 15) }

    it "leaves the unit date unchanged" do
      unit

      expect(result).to be_success
      expect(unit.reload.effective_date).to eq(Date.new(2026, 10, 1))
    end
  end

  context "with a customer timezone" do
    let(:customer) { create(:customer, organization:, timezone: "America/Los_Angeles") }
    let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-11-15T02:00:00Z")) }

    it "syncs the unit to the customer-local effective date" do
      unit

      expect(result).to be_success
      expect(contract_rate_card.reload.effective_date).to eq(Date.new(2026, 11, 14))
      expect(unit.reload.effective_date).to eq(Date.new(2026, 11, 14))
    end
  end

  context "when the customer moved timezone after the card was captured" do
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
    let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-03-01T00:00:00Z")) }
    let(:billing_timezone) { "UTC" }
    let(:contract_rate_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        billing_timezone:,
        effective_date: Date.new(2026, 2, 15),
        billing_anchor_date: Date.new(2026, 2, 15)
      )
    end

    it "derives the start day and inherited anchor in the card timezone" do
      unit

      expect(result).to be_success
      expect(contract_rate_card.reload).to have_attributes(
        billing_timezone: "UTC",
        effective_date: Date.new(2026, 3, 1),
        billing_anchor_date: Date.new(2026, 3, 1)
      )
      expect(unit.reload.effective_date).to eq(Date.new(2026, 3, 1))
    end

    context "when the contract start is edited" do
      before do
        unit
        contract.update!(started_at: Time.zone.parse("2026-04-01T00:00:00Z"))
      end

      it "reseeds on the card's calendar, as Contracts::UpdateService does" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to have_attributes(
          billing_timezone: "UTC",
          effective_date: Date.new(2026, 4, 1),
          billing_anchor_date: Date.new(2026, 4, 1)
        )
      end
    end

    context "with a legacy card without a timezone" do
      let(:billing_timezone) { nil }

      it "falls back to the customer's current timezone and leaves the timezone empty" do
        expect(result).to be_success
        # 2026-03-01T00:00Z is 2026-02-28 19:00 in New York
        expect(contract_rate_card.reload).to have_attributes(
          billing_timezone: nil,
          effective_date: Date.new(2026, 2, 28),
          billing_anchor_date: Date.new(2026, 2, 28)
        )
      end
    end
  end

  context "with a card starting on its own date after the contract's start" do
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", effective_date: Date.new(2026, 12, 1)) }

    it "keeps its date" do
      expect(result.contract_rate_card.reload.effective_date).to eq(Date.new(2026, 12, 1))
    end

    context "when the contract's start moves earlier" do
      subject(:result) { described_class.call(contract_rate_card:, billing_anchor_date:, previous_contract_started_at: Time.zone.parse("2026-11-20")) }

      it "keeps its date" do
        expect(result.contract_rate_card.reload.effective_date).to eq(Date.new(2026, 12, 1))
      end
    end
  end

  context "with a card on the contract's previous start day" do
    subject(:result) { described_class.call(contract_rate_card:, billing_anchor_date:, previous_contract_started_at: Time.zone.parse("2026-12-01")) }

    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", effective_date: Date.new(2026, 12, 1)) }

    it "follows the contract's new start, even an earlier one" do
      expect(result.contract_rate_card.reload.effective_date).to eq(Date.new(2026, 11, 15))
    end
  end

  context "with an anchor of the card's own" do
    let(:billing_anchor_date) { Date.new(2026, 11, 1) }

    it "keeps it" do
      result

      expect(contract_rate_card.reload.billing_anchor_date).to eq(Date.new(2026, 11, 1))
    end
  end

  context "when the contract started in the past" do
    let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-08-15")) }
    let(:rate_card) { create(:rate_card, organization:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.new(2026, 8, 15)) }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-08-01"))
      create(:rate_phase, :contract_level, organization:, contract_rate_card:)
    end

    it "starts at the first unpaid period close" do
      result

      expect(contract_rate_card.reload.next_billing_at).to eq(Time.zone.parse("2026-09-15"))
    end

    context "when leaving clock calculation to activation" do
      subject(:result) { described_class.call(contract_rate_card:, billing_anchor_date:, reset_billing_clock: false) }

      it "seeds the clock with the moved start instead of projecting the first close" do
        expect(contract_rate_card.next_billing_at).not_to eq(contract.started_at)
        expect { result }.not_to change(BillingOperation, :count)
        expect(result).to be_success
        expect(result.contract_rate_card.reload).to have_attributes(
          effective_date: Date.new(2026, 8, 15),
          billing_anchor_date: Date.new(2026, 8, 15),
          next_billing_at: contract.started_at
        )
      end
    end
  end
end
