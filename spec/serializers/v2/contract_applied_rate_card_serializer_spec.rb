# frozen_string_literal: true

require "rails_helper"

RSpec.describe V2::ContractAppliedRateCardSerializer do
  subject(:payload) { described_class.new(contract_rate_card).serialize }

  let(:organization) { contract.organization }
  let(:contract) { create(:contract, external_id: "contract_001") }
  let(:product) { create(:product, organization:, code: "platform") }
  let(:product_filter) { nil }
  let(:rate_card) { create(:rate_card, organization:, code: "seats", product:, product_filter:) }
  let(:deleted_at) { nil }
  let(:next_billing_at) { Time.zone.parse("2026-10-15T00:00:00Z") }
  let(:contract_rate_card) do
    create(
      :contract_rate_card,
      organization:,
      contract:,
      rate_card:,
      # Too precise for a Float, so rendering units as a Float fails the comparison.
      units:,
      effective_date: Date.new(2026, 10, 1),
      billing_anchor_date: Date.new(2026, 10, 15),
      billing_scope: "segment",
      next_billing_at:,
      created_at: Time.zone.parse("2026-09-30T08:00:00Z"),
      updated_at: Time.zone.parse("2026-10-01T09:30:00Z"),
      deleted_at:
    )
  end
  let(:units) { BigDecimal("12.3456789012345678901") }
  let(:flat_payload) do
    {
      lago_id: contract_rate_card.id,
      external_contract_id: "contract_001",
      rate_card_code: "seats",
      product_code: "platform",
      product_filter_code: nil,
      units: BigDecimal("12.3456789012345678901"),
      effective_date: "2026-10-01",
      billing_anchor_date: "2026-10-15",
      billing_scope: "segment",
      next_billing_at: "2026-10-15T00:00:00Z",
      created_at: "2026-09-30T08:00:00Z",
      updated_at: "2026-10-01T09:30:00Z",
      deleted_at: nil
    }
  end

  it "serializes the applied rate card, with a null deletion timestamp" do
    expect(payload).to eq(flat_payload)
  end

  context "when the card prices a product filter" do
    let(:product_filter) { create(:product_filter, organization:, product:, code: "eu") }

    it "renders the filter's code" do
      expect(payload).to eq(flat_payload.merge(product_filter_code: "eu"))
    end
  end

  context "when multiple units rows exist" do
    before do
      create(
        :contract_rate_card_term,
        organization:,
        contract_rate_card:,
        units: BigDecimal("3.25"),
        effective_date: Date.new(2026, 9, 1)
      )
    end

    it "serializes the first effective units row" do
      expect(payload).to eq(flat_payload.merge(units: BigDecimal("3.25")))
    end
  end

  context "when there are no units rows" do
    let(:units) { nil }

    it "serializes null units" do
      expect(payload).to eq(flat_payload.merge(units: nil))
    end
  end

  context "when the applied rate card is deleted" do
    let(:deleted_at) { Time.zone.parse("2026-10-20T16:45:00Z") }

    it "includes the deletion timestamp" do
      expect(payload).to eq(flat_payload.merge(deleted_at: "2026-10-20T16:45:00Z"))
    end
  end

  context "with rate phases" do
    let(:rate_override) { create(:rate_override, organization:, rate_properties: {"amount" => "8"}, min_amount_cents: 100) }
    let(:second_phase) { create(:rate_phase, :contract_level, organization:, contract_rate_card:, code: "second", position: 2, rate_override:) }
    let(:first_phase) do
      create(:rate_phase, :contract_level, organization:, contract_rate_card:, code: "first", position: 1, billing_interval_cycle_count: 3)
    end

    # Created out of position order, next to a deleted phase and another card's phase.
    before do
      second_phase
      first_phase
      create(:rate_phase, :contract_level, organization:, contract_rate_card:, position: 3, deleted_at: Time.current)
      create(:rate_phase, :contract_level, organization:, position: 4)
    end

    it "renders no count of them" do
      expect(payload).to eq(flat_payload)
    end

    context "when the phases are expanded" do
      subject(:payload) { described_class.new(contract_rate_card, includes: %i[rate_phases]).serialize }

      it "embeds the card's kept phases in position order, with their overrides" do
        expect(payload).to eq(
          flat_payload.merge(
            rate_phases: [
              {
                lago_id: first_phase.id,
                code: "first",
                position: 1,
                name: nil,
                billing_interval_cycle_count: 3,
                rate_override: nil,
                deleted_at: nil
              },
              {
                lago_id: second_phase.id,
                code: "second",
                position: 2,
                name: nil,
                billing_interval_cycle_count: nil,
                rate_override: {
                  lago_id: rate_override.id,
                  rate_model: "standard",
                  rate_properties: {"amount" => "8"},
                  min_amount_cents: 100,
                  billing_interval_count: nil,
                  billing_interval_unit: nil,
                  pricing_unit_conversion_rate: nil,
                  deleted_at: nil
                },
                deleted_at: nil
              }
            ]
          )
        )
      end
    end
  end

  # An exhausted chain must not fall back to computing a new cycle.
  context "when the billing schedule has run out" do
    before do
      contract_rate_card
      travel_to(Time.zone.parse("2026-10-01T09:30:00Z")) { contract_rate_card.update!(next_billing_at: nil) }
    end

    it "renders a null next billing time" do
      expect(payload).to eq(flat_payload.merge(next_billing_at: nil))
    end
  end
end
