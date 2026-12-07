# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::PlanRateCards::RatePhasesController do
  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:rate_card) { create(:rate_card, organization:) }
  let!(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card:) }

  describe "GET /api/v2/plans/:plan_code/applied_rate_cards/:rate_card_code/rate_phases" do
    subject { get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases") }

    let!(:rate_phase) { create(:rate_phase, organization:, plan_rate_card:, position: 1) }

    include_examples "requires API permission", "plan_rate_card", "read"

    it "returns the entry's rate phases with their codes" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rate_phases].map { |phase| phase[:lago_id] }).to eq([rate_phase.id])
      expect(json[:rate_phases].map { |phase| phase[:code] }).to eq([rate_phase.code])
    end

    context "with pagination parameters" do
      subject do
        get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases", {page: 2, limit: 1})
      end

      it "returns a bad request error for each parameter" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "not_paginated", field: "page", meta: {}}, {code: "not_paginated", field: "limit", meta: {}}])
      end
    end

    context "when the plan rate card does not exist" do
      subject { get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/unknown/rate_phases") }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("applied_rate_card")
      end
    end
  end

  describe "POST /api/v2/plans/:plan_code/applied_rate_cards/:rate_card_code/rate_phases" do
    subject do
      post_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases", {rate_phase: phase_params})
    end

    let!(:terminal) { create(:rate_phase, organization:, plan_rate_card:, position: 1, billing_interval_cycle_count: nil) }
    let(:phase_params) { {code: "launch", name: "Launch", billing_interval_cycle_count: 3} }

    include_examples "requires API permission", "plan_rate_card", "write"

    context "when the rate specifies pricing_group_keys" do
      let(:phase_params) { super().merge(rate_override: {rate_properties: {pricing_group_keys: nil}}) }

      it "rejects the grouping field" do
        expect { subject }.not_to change(RateOverride, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "not_allowed_on_rate", field: "rate_override.rate_properties.pricing_group_keys", meta: {}}])
      end
    end

    context "when the pricing unit conversion rate is not a number" do
      let(:rate_card) { create(:rate_card, organization:, applied_pricing_unit_code: "credits") }
      let(:phase_params) do
        super().merge(rate_override: {rate_model: "standard", rate_properties: {amount: "5"}, pricing_unit_conversion_rate: "abc"})
      end

      it "rejects the request without creating a phase or an override" do
        expect { subject }.to not_change(RatePhase, :count).and not_change(RateOverride, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "value_is_invalid", field: "pricing_unit_conversion_rate", meta: {}}])
        expect(terminal.reload.position).to eq(1)
      end
    end

    it "inserts the phase before the indefinite tail" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rate_phase][:code]).to eq("launch")
      expect(json[:rate_phase][:position]).to eq(1)
      expect(terminal.reload.position).to eq(2)
    end

    context "with a rate override" do
      let(:phase_params) do
        {
          code: "trial",
          name: "trial",
          billing_interval_cycle_count: 3,
          rate_override: {rate_model: "standard", rate_properties: {amount: "0"}, min_amount_cents: 0}
        }
      end

      it "creates the override and returns it on the phase" do
        subject

        expect(response).to have_http_status(:success)
        override = json[:rate_phase][:rate_override]
        expect(override[:lago_id]).to be_present
        expect(override[:rate_model]).to eq("standard")
      end
    end

    context "when inserting an indefinite phase before the end" do
      let(:phase_params) { {position: 1, billing_interval_cycle_count: nil} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "indefinite_phase_must_be_last", field: "billing_interval_cycle_count", meta: {}}])
      end
    end
  end

  describe "PUT /api/v2/plans/:plan_code/applied_rate_cards/:rate_card_code/rate_phases/:code" do
    subject do
      put_with_token(
        organization,
        "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
        {rate_phase: phase_params}
      )
    end

    let(:phase_params) { {name: "Renamed"} }
    let!(:rate_phase) { create(:rate_phase, organization:, plan_rate_card:, position: 1, code: "launch") }

    include_examples "requires API permission", "plan_rate_card", "write"

    it "updates the phase" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rate_phase][:name]).to eq("Renamed")
    end

    context "when the override specifies pricing_group_keys" do
      let(:phase_params) { {rate_override: {rate_model: "standard", rate_properties: {amount: "5", pricing_group_keys: ["region"]}}} }
      let(:override) { create(:rate_override, organization:, rate_properties: {amount: "10"}) }

      before { rate_phase.update!(rate_override: override) }

      it "rejects the request and keeps the existing override" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "not_allowed_on_rate", field: "rate_override.rate_properties.pricing_group_keys", meta: {}}])
        expect(rate_phase.reload.rate_override).to eq(override)
        expect(override.reload.rate_properties).to eq("amount" => "10")
      end
    end

    context "when the pricing unit conversion rate is not a number" do
      let(:rate_card) { create(:rate_card, organization:, applied_pricing_unit_code: "credits") }
      let(:phase_params) do
        {name: "Renamed", rate_override: {rate_model: "standard", rate_properties: {amount: "5"}, pricing_unit_conversion_rate: "abc"}}
      end
      let(:override) do
        create(:rate_override, organization:, rate_properties: {amount: "10"}, pricing_unit_conversion_rate: "0.5")
      end

      before { rate_phase.update!(rate_override: override) }

      it "rejects the request and keeps the phase, its override and its conversion rate" do
        expect { subject }.not_to change(RateOverride, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "value_is_invalid", field: "pricing_unit_conversion_rate", meta: {}}])
        expect(rate_phase.reload.name).to be_nil
        expect(rate_phase.rate_override).to eq(override)
        expect(override.reload.rate_properties).to eq("amount" => "10")
        expect(override.pricing_unit_conversion_rate).to eq(BigDecimal("0.5"))
      end
    end

    context "when a position is provided" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
          {rate_phase: {position:}}
        )
      end

      let(:position) { 2 }

      before do
        create(:rate_phase, organization:, plan_rate_card:, position: 2, code: "ramp", billing_interval_cycle_count: 6)
        create(:rate_phase, organization:, plan_rate_card:, position: 3, code: "forever", billing_interval_cycle_count: nil)
      end

      it "moves the phase" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:rate_phase][:position]).to eq(2)
        expect(plan_rate_card.rate_phases.order(:position).pluck(:code)).to eq(%w[ramp launch forever])
      end

      context "when it is a boolean" do
        let(:position) { true }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:details]).to eq([{code: "positions_must_be_contiguous", field: "position", meta: {}}])
          expect(plan_rate_card.rate_phases.order(:position).pluck(:code)).to eq(%w[launch ramp forever])
        end
      end

      context "when it is an explicit null" do
        let(:position) { nil }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:details]).to eq([{code: "positions_must_be_contiguous", field: "position", meta: {}}])
        end
      end

      context "when it is the tail's slot" do
        let(:position) { 3 }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:details]).to eq([{code: "last_phase_must_be_indefinite", field: "position", meta: {}}])
          expect(plan_rate_card.rate_phases.order(:position).pluck(:code)).to eq(%w[launch ramp forever])
        end
      end
    end

    context "when making the tail finite" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
          {rate_phase: {billing_interval_cycle_count: 4}}
        )
      end

      let!(:rate_phase) { create(:rate_phase, organization:, plan_rate_card:, position: 1, code: "forever", billing_interval_cycle_count: nil) }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "last_phase_must_be_indefinite", field: "billing_interval_cycle_count", meta: {}}])
      end
    end

    context "when the override is an explicit null" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
          {rate_phase: {rate_override: nil}}
        )
      end

      let(:override) { create(:rate_override, organization:) }

      before { rate_phase.update!(rate_override_id: override.id) }

      it "clears the override" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:rate_phase][:rate_override]).to be_nil
        expect(rate_phase.reload.rate_override).to be_nil
        expect(override.reload).to be_discarded
      end
    end

    context "when the override is an empty object" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
          {rate_phase: {rate_override: {}}}
        )
      end

      let(:override) { create(:rate_override, organization:) }

      before { rate_phase.update!(rate_override_id: override.id) }

      it "fails validation instead of clearing the override" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(rate_phase.reload.rate_override).to eq(override)
      end
    end

    context "when the rate_phase wrapper is missing" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
          {}
        )
      end

      it "returns a bad request error keyed by the missing parameter" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "missing_parameter",
          details: [{code: "missing", field: "rate_phase", meta: {}}]
        )
      end
    end

    context "when the override names a structural card field" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{rate_phase.code}",
          {rate_phase: {rate_override: {rate_model: "standard", rate_properties: {amount: "0.02"}, billing_timing: "advance"}}}
        )
      end

      it "rejects it instead of silently dropping the field" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "not_overridable", field: "billing_timing", meta: {}}])
        expect(rate_phase.reload.rate_override).to be_nil
      end
    end

    context "when the phase does not exist" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/unknown",
          {rate_phase: {name: "Renamed"}}
        )
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("rate_phase")
      end
    end
  end

  describe "DELETE /api/v2/plans/:plan_code/applied_rate_cards/:rate_card_code/rate_phases/:code" do
    subject do
      delete_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards/#{rate_card.code}/rate_phases/#{phase_code}")
    end

    let(:phase_code) { launch.code }
    let(:launch_override) { nil }
    let!(:launch) { create(:rate_phase, organization:, plan_rate_card:, position: 1, billing_interval_cycle_count: 3, rate_override: launch_override) }
    let!(:terminal) { create(:rate_phase, organization:, plan_rate_card:, position: 2, billing_interval_cycle_count: nil) }

    include_examples "requires API permission", "plan_rate_card", "write"

    it "deletes the phase and shifts the tail up" do
      subject

      expect(response).to have_http_status(:success)
      expect(launch.reload).to be_discarded
      expect(terminal.reload.position).to eq(1)
      expect(json[:rate_phase][:deleted_at]).to eq(launch.deleted_at.iso8601(6))
    end

    context "with a rate override" do
      let(:launch_override) { create(:rate_override, organization:) }

      it "returns the override with its deletion date" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:rate_phase][:rate_override][:deleted_at]).to eq(launch_override.reload.deleted_at.iso8601(6))
      end
    end

    context "when deleting the indefinite tail" do
      let(:phase_code) { terminal.code }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "indefinite_phase_not_deletable", field: "rate_phase", meta: {}}])
        expect(terminal.reload).not_to be_discarded
        expect(launch.reload.billing_interval_cycle_count).to eq(3)
      end
    end
  end
end
