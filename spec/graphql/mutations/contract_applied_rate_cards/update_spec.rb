# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractAppliedRateCards::Update do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, :pending, organization:) }
  let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, units: 5) }
  let(:input) { {id: contract_rate_card.id, units: 20, billingScope: "segment"} }
  let(:mutation) do
    <<~GQL
      mutation($input: UpdateContractAppliedRateCardInput!) {
        updateContractAppliedRateCard(input: $input) {
          id
          units
          scheduledUnits
          scheduledUnitsEffectiveAt
          billingAnchorDate
          billingScope
          nextBillingAt
        }
      }
    GQL
  end

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:membership) { create(:membership, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "updates the units and billing scope" do
    response = execution["data"]["updateContractAppliedRateCard"]

    expect(response["id"]).to eq(contract_rate_card.id)
    expect(response["units"]).to eq(20.0)
    expect(response["billingScope"]).to eq("segment")
    expect(contract_rate_card.reload.terms.sole.units).to eq(20)
  end

  context "when units are cleared" do
    let(:input) { {id: contract_rate_card.id, units: nil} }

    it "removes the units" do
      expect(execution["data"]["updateContractAppliedRateCard"]["units"]).to be_nil
      expect(contract_rate_card.reload.terms).to be_empty
    end
  end

  context "with a plan-derived card" do
    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:contract) { create(:contract, :pending, organization:, catalog_plan:) }
    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, billing_scope: "segment", units: 5) }
    let(:contract_rate_card) do
      plan_rate_card
      Contracts::MaterializeRateCardsService.call!(contract:).contract_rate_cards.sole
    end
    let(:input) { super().merge(billingScope: "cycle") }

    it "overrides the inherited scope without changing the plan" do
      response = execution["data"]["updateContractAppliedRateCard"]

      expect(response["billingScope"]).to eq("cycle")
      expect(contract_rate_card.reload.billing_scope).to eq("cycle")
      expect(plan_rate_card.reload.billing_scope).to eq("segment")
    end

    context "when the scope is null" do
      let(:input) { super().merge(billingScope: nil) }

      it "keeps the inherited scope" do
        response = execution["data"]["updateContractAppliedRateCard"]

        expect(response["billingScope"]).to eq("segment")
        expect(contract_rate_card.reload.billing_scope).to eq("segment")
      end
    end
  end

  context "when billingScope is explicitly null" do
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, units: 5, billing_scope: "segment") }
    let(:input) { super().merge(billingScope: nil) }

    it "keeps segment billing and updates the supplied units" do
      response = execution["data"]["updateContractAppliedRateCard"]

      expect(response["billingScope"]).to eq("segment")
      expect(response["units"]).to eq(20.0)
      expect(contract_rate_card.reload.billing_scope).to eq("segment")
      expect(contract_rate_card.terms.sole.units).to eq(20)
    end
  end

  context "when the anchor is cleared" do
    let(:input) { {id: contract_rate_card.id, billingAnchorDate: nil} }

    it "rejects the anchor as invalid" do
      expect_unprocessable_entity(execution, details: {billingAnchorDate: ["value_is_invalid"]})

      expect(contract_rate_card.reload.billing_anchor_date).to eq(Date.current)
    end
  end

  context "when the anchor moves on a card with a rate" do
    let(:contract) do
      create(:contract, :pending, organization:, started_at: Time.zone.parse("2026-11-01"))
    end
    let(:rate_card) { create(:rate_card, organization:) }
    let(:contract_rate_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        rate_card:,
        effective_date: Date.new(2026, 11, 1),
        billing_anchor_date: Date.new(2026, 11, 1)
      )
    end
    let(:input) { {id: contract_rate_card.id, billingAnchorDate: "2026-11-15"} }

    around { |example| travel_to(Time.zone.parse("2026-09-30T12:00:00Z")) { example.run } }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-09-01"))
      create(:rate_phase, :contract_level, organization:, contract_rate_card:)
    end

    it "moves the anchor and reseeds the billing clock" do
      response = execution["data"]["updateContractAppliedRateCard"]

      expect(response["billingAnchorDate"]).to eq("2026-11-15")
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.zone.parse("2026-11-15"))
    end
  end

  context "when the contract is already active" do
    let(:contract) { create(:contract, organization:) }

    it "rejects the change as locked" do
      expect_unprocessable_entity(execution, details: {contract: ["contract_locked"]})

      expect(contract_rate_card.reload.terms.sole.units).to eq(5)
      expect(contract_rate_card.billing_scope).to eq("cycle")
    end
  end

  context "when changing an active contract's units explicitly" do
    let(:customer) { create(:customer, organization:) }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 9, 1)) }
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, units: 5,
        effective_date: Date.new(2026, 9, 1), billing_anchor_date: Date.new(2026, 9, 1))
    end
    let(:input) { {id: contract_rate_card.id, units: 8, applyUnits: "now"} }

    let(:rate_effective_from) { Time.utc(2026, 9, 1) }

    before { create(:rate_card_rate, organization:, rate_card:, effective_from: rate_effective_from) }

    it "records the change without replacing the original units" do
      freeze_time do
        expect(execution["errors"]).to be_nil
        expect(execution.dig("data", "updateContractAppliedRateCard", "units")).to eq(8.0)
        expect(contract_rate_card.reload.units_changes.find_by(billing_at: Time.current)).to have_attributes(units: 8)
        expect(contract_rate_card.terms.first.units).to eq(5)
      end
    end

    context "when applying at the next billing period" do
      let(:input) { {id: contract_rate_card.id, units: 8, applyUnits: "next_billing_period"} }

      around { |example| travel_to(Time.utc(2026, 9, 15)) { example.run } }

      it "returns current units and the accepted scheduled change" do
        expect(execution.dig("data", "updateContractAppliedRateCard").slice("units", "scheduledUnits", "scheduledUnitsEffectiveAt"))
          .to eq("units" => 5.0, "scheduledUnits" => 8.0, "scheduledUnitsEffectiveAt" => "2026-10-01T00:00:00Z")
      end
    end

    context "when the first price is not effective yet" do
      let(:rate_effective_from) { Time.utc(2026, 9, 20) }

      around { |example| travel_to(Time.utc(2026, 9, 15)) { example.run } }

      it "returns a validation error without recording a units change" do
        expect_unprocessable_entity(execution, details: {units: ["no_effective_rate"]})
        expect(contract_rate_card.reload.units_changes).to be_empty
        expect(contract_rate_card.terms.sole.units).to eq(5)
      end
    end
  end

  context "when the contract is terminated" do
    let(:contract) { create(:contract, :terminated, organization:) }

    it "rejects the change as locked" do
      expect_unprocessable_entity(execution, details: {contract: ["contract_locked"]})

      expect(contract_rate_card.reload.terms.sole.units).to eq(5)
    end
  end

  context "when the rate card belongs to another organization" do
    let(:contract_rate_card) { create(:contract_rate_card, organization: create(:organization), units: 5) }

    it "returns a not found error" do
      expect_not_found(execution)
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: organization.feature_flags - ["product_catalog"]) }

    it "returns a feature unavailable error" do
      expect(execution["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
