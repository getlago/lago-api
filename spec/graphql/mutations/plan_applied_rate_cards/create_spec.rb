# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanAppliedRateCards::Create do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:input) { {planId: catalog_plan.id, rateCardCode: rate_card.code, units: 10.0} }
  let(:mutation) do
    <<~GQL
      mutation($input: CreatePlanAppliedRateCardInput!) {
        createPlanAppliedRateCard(input: $input) {
          id
          units
          billingScope
          ratePhasesCount
          product { id }
          rateCard { id }
        }
      }
    GQL
  end

  let(:required_permission) { "plans:update" }

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:rate_card) { create(:rate_card, organization:) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "assigns the product to the plan with a default rate phase" do
    response = execution["data"]["createPlanAppliedRateCard"]

    expect(response["product"]["id"]).to eq(rate_card.product.id)
    expect(response["rateCard"]["id"]).to eq(rate_card.id)
    expect(response["units"]).to eq(10.0)
    expect(response["billingScope"]).to eq("cycle")
    expect(response["ratePhasesCount"]).to eq(1)
  end

  context "with segment billing scope" do
    let(:input) { super().merge(billingScope: "segment") }

    it "creates the entry with segment billing scope" do
      expect(execution["data"]["createPlanAppliedRateCard"]["billingScope"]).to eq("segment")
      expect(catalog_plan.applied_rate_cards.sole.billing_scope).to eq("segment")
    end
  end

  context "with a null billing scope" do
    let(:input) { super().merge(billingScope: nil) }

    it "uses cycle billing and keeps the supplied units" do
      expect(execution["data"]["createPlanAppliedRateCard"]).to include("billingScope" => "cycle", "units" => 10.0)
      expect(catalog_plan.applied_rate_cards.sole).to have_attributes(billing_scope: "cycle", units: 10)
    end
  end

  context "with an invalid billing scope" do
    let(:input) { super().merge(billingScope: "unknown") }

    it "fails input validation without creating a card or phases or enqueuing a webhook" do
      expect { execution }
        .to not_change(PlanRateCard, :count)
        .and not_change(RatePhase, :count)
        .and not_have_enqueued_job(SendWebhookJob)

      expect(execution["data"]).to be_nil
      expect(execution.dig("errors", 0, "extensions", "problems")).to contain_exactly(a_hash_including("path" => ["billingScope"]))
    end
  end

  context "with nested rate phases" do
    let(:input) do
      {
        planId: catalog_plan.id,
        rateCardCode: rate_card.code,
        ratePhases: [
          {code: "launch", position: 1, name: "Launch", billingIntervalCycleCount: 3},
          {code: "standard", position: 2, name: "Standard"}
        ]
      }
    end

    it "creates the entry with the provided phases" do
      result_data = execution["data"]["createPlanAppliedRateCard"]

      expect(result_data["ratePhasesCount"]).to eq(2)
    end

    context "when the list is explicitly empty" do
      let(:input) { {planId: catalog_plan.id, rateCardCode: rate_card.code, ratePhases: []} }

      it "returns an error" do
        expect_graphql_error(result: execution, message: :unprocessable_entity)
      end
    end
  end
end
