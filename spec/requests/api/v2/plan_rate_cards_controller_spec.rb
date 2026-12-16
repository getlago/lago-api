# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::PlanRateCardsController do
  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:rate_card) { create(:rate_card, organization:) }
  let(:flat_keys) { %i[lago_id plan_code rate_card_code product_code product_filter_code units billing_scope created_at updated_at deleted_at] }

  describe "POST /api/v2/plans/:plan_code/applied_rate_cards" do
    subject { post_with_token(organization, "/api/v2/plans/#{plan_code}/applied_rate_cards", {applied_rate_card: create_params}) }

    let(:plan_code) { catalog_plan.code }
    let(:create_params) do
      {rate_card_code: rate_card.code, units: "10"}
    end

    include_examples "requires API permission", "plan_rate_card", "write"

    context "when the rate specifies pricing_group_keys" do
      let(:create_params) { super().merge(rate_phases: [{rate_override: {rate_properties: {pricing_group_keys: ["region"]}}}]) }

      it "rejects the grouping field" do
        expect { subject }.not_to change(PlanRateCard, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "not_allowed_on_rate", field: "rate_phases[0].rate_override.rate_properties.pricing_group_keys", meta: {}}])
      end
    end

    it "assigns the rate card to the plan with a default rate phase" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_card][:lago_id]).to be_present
      expect(json[:applied_rate_card][:plan_code]).to eq(catalog_plan.code)
      expect(json[:applied_rate_card][:rate_card_code]).to eq(rate_card.code)
      expect(json[:applied_rate_card][:billing_scope]).to eq("cycle")
      expect(json[:applied_rate_card].keys).to eq(flat_keys)
      expect(PlanRateCard.find(json[:applied_rate_card][:lago_id]).rate_phases.count).to eq(1)
    end

    context "with segment billing scope" do
      let(:create_params) { super().merge(billing_scope: "segment") }

      it "creates the entry with segment billing scope" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card][:billing_scope]).to eq("segment")
        expect(catalog_plan.applied_rate_cards.sole.billing_scope).to eq("segment")
      end
    end

    context "with a null billing scope" do
      let(:create_params) { super().merge(billing_scope: nil) }

      it "uses cycle billing and keeps the supplied units" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card]).to include(billing_scope: "cycle", units: "10.0")
        expect(catalog_plan.applied_rate_cards.sole).to have_attributes(billing_scope: "cycle", units: 10)
      end
    end

    context "with an invalid billing scope" do
      let(:create_params) { super().merge(billing_scope: "unknown") }

      it "rejects the scope without creating a card, phase, or webhook" do
        expect { subject }
          .to not_change(PlanRateCard, :count)
          .and not_change(RatePhase, :count)
          .and not_change(Webhook, :count)
          .and not_have_enqueued_job(SendWebhookJob)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "billing_scope", meta: {}}])
      end
    end

    context "when the plan does not exist" do
      let(:plan_code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    context "when the rate card does not exist" do
      let(:create_params) { {rate_card_code: "unknown"} }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("rate_card")
      end
    end
  end

  describe "GET /api/v2/plans/:plan_code/applied_rate_cards" do
    subject { get_with_token(organization, "/api/v2/plans/#{plan_code}/applied_rate_cards") }

    let(:plan_code) { catalog_plan.code }
    let!(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:) }

    before { create(:plan_rate_card, organization:) }

    include_examples "requires API permission", "plan_rate_card", "read"

    it "returns the plan's entries only" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_cards].map { |i| i[:lago_id] }).to eq([plan_rate_card.id])
      expect(json[:applied_rate_cards].sole.keys).to eq(flat_keys)
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    context "with a default card and filtered cards of one product" do
      let(:product) { create(:product, organization:, code: "api") }
      let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card: create(:rate_card, organization:, product:)) }
      let(:queries) { Hash.new(0) }

      before do
        %w[eu us].each do |filter_code|
          product_filter = create(:product_filter, organization:, product:, code: filter_code)
          create(:plan_rate_card, organization:, catalog_plan:, rate_card: create(:rate_card, organization:, product:, product_filter:))
        end
      end

      it "tells the cards apart, loading the products and filters once" do
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, event|
          %w[products product_filters].each { |table| queries[table] += 1 if event[:sql].include?(%(FROM "#{table}")) }
        end

        subject

        expect(json[:applied_rate_cards].map { [it[:product_code], it[:product_filter_code]] })
          .to match_array([["api", nil], ["api", "eu"], ["api", "us"]])
        expect(queries).to eq("products" => 1, "product_filters" => 1)
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
    end

    context "with include_total_count" do
      subject { get_with_token(organization, "/api/v2/plans/#{plan_code}/applied_rate_cards", {include_total_count: true}) }

      before do
        create(:plan_rate_card, organization:, catalog_plan:)
        create(:plan_rate_card, organization:, catalog_plan:, deleted_at: Time.current)
      end

      it "counts the kept rate cards of the plan" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil, total_count: 2)
      end
    end

    context "with an invalid limit and an unknown plan" do
      subject { get_with_token(organization, "/api/v2/plans/unknown/applied_rate_cards", {limit: 0}) }

      it "rejects the pagination parameters first" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_pagination_limit")
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :applied_rate_cards, model: PlanRateCard do
      let(:paginated_path) { "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards" }
      let(:create_paginated_record) { ->(created_at) { create(:plan_rate_card, organization:, catalog_plan:, created_at:) } }
      # Rendered under the same collection name, from another table.
      let(:other_table_record) { create(:contract_rate_card, organization:) }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :applied_rate_cards do
      let(:filtered_path) { "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards" }
      let(:create_filtered_record) { ->(created_at) { create(:plan_rate_card, organization:, catalog_plan:, created_at:) } }
    end

    context "when the plan does not exist" do
      let(:plan_code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan")
      end
    end
  end

  context "with a nested rate_phases sequence" do
    subject do
      post_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards", {applied_rate_card: {
        rate_card_code: rate_card.code,
        units: "1",
        rate_phases: [
          {code: "launch", position: 1, name: "Launch", billing_interval_cycle_count: 3, rate_override: {rate_model: "standard", rate_properties: {amount: "0.02"}}},
          {code: "standard", position: 2, name: "Standard", billing_interval_cycle_count: nil}
        ]
      }})
    end

    it "creates the entry with the provided phases and overrides in one call" do
      subject

      expect(response).to have_http_status(:success)
      expect(PlanRateCard.find(json[:applied_rate_card][:lago_id]).rate_phases.pluck(:code)).to eq(%w[launch standard])
      expect(RateOverride.count).to eq(1)
    end

    context "when no phase is indefinite" do
      subject do
        post_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards", {applied_rate_card: {
          rate_card_code: rate_card.code,
          rate_phases: [
            {code: "a", position: 1, billing_interval_cycle_count: 2},
            {code: "b", position: 2, billing_interval_cycle_count: 3}
          ]
        }})
      end

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "last_phase_must_be_indefinite", field: "rate_phases", meta: {}}])
      end
    end

    context "when the list is explicitly empty" do
      subject do
        post_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards", {applied_rate_card: {
          rate_card_code: rate_card.code, rate_phases: []
        }})
      end

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "value_is_mandatory", field: "rate_phases", meta: {}}])
      end
    end
  end

  describe "GET /api/v2/plans/:plan_code/applied_rate_cards/:code" do
    subject { get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{plan_rate_card.rate_card.code}") }

    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:) }

    include_examples "requires API permission", "plan_rate_card", "read"

    it "returns the plan product" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_card][:lago_id]).to eq(plan_rate_card.id)
      expect(json[:applied_rate_card]).to include(deleted_at: nil)
      expect(json[:applied_rate_card].keys).to eq(flat_keys)
    end

    context "when it does not exist" do
      subject { get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/unknown") }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("applied_rate_card")
      end
    end
  end

  describe "PUT /api/v2/plans/:plan_code/applied_rate_cards/:code" do
    subject do
      put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{plan_rate_card.rate_card.code}", {
        applied_rate_card: update_params
      })
    end

    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, units: 5) }
    let(:update_params) { {units: "12", billing_scope: "segment"} }

    include_examples "requires API permission", "plan_rate_card", "write"

    it "updates the units and billing scope" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_card]).to include(units: "12.0", billing_scope: "segment")
      expect(plan_rate_card.reload.billing_scope).to eq("segment")
    end

    context "with a null billing scope" do
      let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, units: 5, billing_scope: "segment") }
      let(:update_params) { super().merge(billing_scope: nil) }

      it "keeps segment billing and updates the supplied units" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card]).to include(billing_scope: "segment", units: "12.0")
        expect(plan_rate_card.reload).to have_attributes(billing_scope: "segment", units: 12)
      end
    end

    context "with an invalid billing scope" do
      let(:update_params) { super().merge(billing_scope: "unknown") }

      before { create(:rate_phase, organization:, plan_rate_card:) }

      it "rejects the scope without changing the card or its phases or enqueuing a webhook" do
        expect { subject }
          .to not_change { plan_rate_card.reload.attributes }
          .and not_change { plan_rate_card.rate_phases.order(:id).map(&:attributes) }
          .and not_have_enqueued_job(SendWebhookJob)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "billing_scope", meta: {}}])
      end
    end

    context "when the plan has contracts" do
      before { create(:contract, catalog_plan:, organization:) }

      it "rejects the change as locked and preserves the billing scope" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "plan_locked", field: "plan", meta: {}}])
        expect(plan_rate_card.reload.billing_scope).to eq("cycle")
      end
    end

    context "when it does not exist" do
      subject { put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/unknown", {applied_rate_card: {units: "12"}}) }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("applied_rate_card")
      end
    end
  end

  describe "DELETE /api/v2/plans/:plan_code/applied_rate_cards/:code" do
    subject { delete_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{plan_rate_card.rate_card.code}") }

    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:) }

    include_examples "requires API permission", "plan_rate_card", "write"

    it "soft deletes the entry" do
      subject

      expect(response).to have_http_status(:success)
      expect(catalog_plan.reload.applied_rate_cards).to be_empty
      expect(json[:applied_rate_card][:deleted_at]).to eq(plan_rate_card.reload.deleted_at.iso8601(6))
    end

    context "when the plan has contracts" do
      before { create(:contract, catalog_plan:, organization:) }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
      end
    end

    context "when a plan credit allocation names the rate card's product" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }

      before { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: plan_rate_card.rate_card.product) }

      it "refuses the removal and keeps the applied rate card" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "attached_to_credit_allocations", field: "rate_card", meta: {}}])
        expect(plan_rate_card.reload).not_to be_discarded
      end
    end
  end
end
