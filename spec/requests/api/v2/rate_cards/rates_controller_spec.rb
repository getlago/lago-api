# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::RateCards::RatesController do
  let(:organization) { create(:organization) }
  let(:rate_card) { create(:rate_card, organization:) }

  describe "POST /api/v2/rate_cards/:rate_card_id/rates" do
    subject { post_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates", {rate: create_params}) }

    let(:day) { 1.month.from_now.to_date.iso8601 }
    let(:create_params) do
      {
        code: "launch_price",
        effective_from: 1.month.from_now.to_date.iso8601,
        rate_model: "standard",
        rate_properties: {amount: "12"},
        billing_interval_unit: "month"
      }
    end

    before { travel_to(Time.zone.parse("2026-11-01")) }

    include_examples "requires API permission", "rate_card", "write"

    context "when the rate specifies pricing_group_keys" do
      let(:create_params) { super().merge(rate_properties: {amount: "12", pricing_group_keys: ["region"]}) }

      it "rejects the grouping field" do
        expect { subject }.not_to change(RateCardRate, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "not_allowed_on_rate", field: "rate_properties.pricing_group_keys", meta: {}}])
      end
    end

    it "appends a rate to the rate card" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rate][:lago_id]).to be_present
      expect(json[:rate][:rate_model]).to eq("standard")
      expect(json[:rate][:status]).to eq("pending")
    end

    it "returns effective_from as a midnight datetime on an arrears card" do
      subject

      expect(json[:rate][:effective_from]).to eq(1.month.from_now.beginning_of_day.iso8601(6))
    end

    context "when an arrears card receives a datetime string" do
      before { create_params[:effective_from] = "#{day}T17:00:00Z" }

      it "canonicalizes it to its day's midnight" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:rate][:effective_from]).to eq("#{day}T00:00:00.000000Z")
      end

      context "when the day already has a rate" do
        before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse(day)) }

        it "returns a value_already_exist error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:details]).to eq([{code: "value_already_exist", field: "effective_from", meta: {}}])
        end
      end
    end

    context "with an advance card" do
      let(:rate_card) { create(:rate_card, organization:, billing_timing: "advance") }

      before { create_params[:effective_from] = "#{day}T17:00:00Z" }

      it "accepts a datetime and returns it in full" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:rate][:effective_from]).to eq("#{day}T17:00:00.000000Z")
      end
    end

    context "when effective_from is unparseable" do
      before { create_params[:effective_from] = "hello" }

      it "returns value_is_invalid rather than value_is_mandatory" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "value_is_invalid", field: "effective_from", meta: {}}])
      end
    end

    context "when effective_from is omitted" do
      before { create_params.delete(:effective_from) }

      it "returns value_is_mandatory" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "value_is_mandatory", field: "effective_from", meta: {}}])
      end
    end

    context "when min_amount_cents does not fit its column" do
      let(:create_params) { super().merge(min_amount_cents: 10**20) }

      it "returns a validation error instead of a 500" do
        expect { subject }.not_to change(RateCardRate, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_out_of_range", field: "base", meta: {}}])
      end
    end

    context "when the conversion rate is not a number" do
      let(:rate_card) { create(:rate_card, organization:, applied_pricing_unit_code: "credits") }
      let(:create_params) { super().merge(applied_pricing_unit_conversion_rate: "abc") }

      it "returns value_is_invalid instead of saving zero" do
        expect { subject }.not_to change(RateCardRate, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_invalid", field: "applied_pricing_unit_conversion_rate", meta: {}}]
        )
      end
    end

    context "when the rate card does not exist" do
      subject { post_with_token(organization, "/api/v2/rate_cards/unknown/rates", {rate: create_params}) }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("rate_card")
      end
    end
  end

  describe "PUT /api/v2/rate_cards/:rate_card_id/rates/:code" do
    subject { put_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{rate.code}", {rate: update_params}) }

    let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.from_now.beginning_of_day) }
    let(:update_params) { {min_amount_cents: 500} }

    context "when updating the code on an unattached card" do
      let(:update_params) { {code: "renamed"} }

      it "updates the code" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:rate][:code]).to eq("renamed")
      end
    end

    context "when the rate specifies pricing_group_keys" do
      let(:update_params) { {rate_properties: {amount: "15", pricing_group_keys: []}} }

      it "rejects the grouping field" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "not_allowed_on_rate", field: "rate_properties.pricing_group_keys", meta: {}}])
      end
    end

    it "updates the pending rate" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rate][:min_amount_cents]).to eq(500)
    end

    context "when updating the rate_properties" do
      let(:update_params) { {rate_properties: {amount: "15"}} }

      it "replans the cards using the rate after commit" do
        expect { subject }.to have_enqueued_job_after_commit(RateCardRates::ApplyRateChangeJob).with(rate.id)
        expect(response).to have_http_status(:success)
      end
    end

    context "when the body resends the current values" do
      let(:update_params) { {code: rate.code, rate_properties: {amount: "10"}, min_amount_cents: 0} }

      it "updates the rate without replanning the cards using it" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("rate_card_rate.updated", rate)
          .and not_have_enqueued_job(RateCardRates::ApplyRateChangeJob)
        expect(response).to have_http_status(:success)
      end
    end

    context "when the conversion rate is not a number" do
      let(:rate_card) { create(:rate_card, organization:, applied_pricing_unit_code: "credits") }
      let(:rate) do
        create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.from_now.beginning_of_day, applied_pricing_unit_conversion_rate: 2)
      end
      let(:update_params) { {applied_pricing_unit_conversion_rate: "abc", min_amount_cents: 500} }

      it "returns value_is_invalid and keeps the rate unchanged" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_invalid", field: "applied_pricing_unit_conversion_rate", meta: {}}]
        )
        rate.reload
        expect(rate.applied_pricing_unit_conversion_rate).to eq(2)
        expect(rate.min_amount_cents).to eq(0)
      end
    end

    context "when the rate does not exist" do
      subject { put_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/unknown", {rate: update_params}) }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("rate_card_rate")
      end
    end
  end

  describe "GET /api/v2/rate_cards/:rate_card_id/rates/:code" do
    subject { get_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{rate.code}") }

    let(:rate) { create(:rate_card_rate, organization:, rate_card:) }

    include_examples "requires API permission", "rate_card", "read"

    it "returns the rate" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rate][:lago_id]).to eq(rate.id)
      expect(json[:rate]).to include(effective_from: rate.effective_from.iso8601(6), created_at: rate.created_at.iso8601(6), updated_at: rate.updated_at.iso8601(6), deleted_at: nil)
    end
  end

  describe "GET /api/v2/rate_cards/:rate_card_id/rates" do
    subject { get_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates") }

    let!(:rate) { create(:rate_card_rate, organization:, rate_card:) }

    before { create(:rate_card_rate, organization:) }

    include_examples "requires API permission", "rate_card", "read"

    it "returns only the rates of the rate card" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:rates].map { it[:lago_id] }).to eq([rate.id])
      expect(json[:rates].sole[:rate_card_code]).to eq(rate_card.code)
    end

    context "with offset pagination parameters" do
      subject { get_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates", {page: 2, per_page: 1}) }

      it "returns a bad request error, since the rates are returned whole" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_pagination_parameter")
        expect(json[:details]).to eq([{code: "not_paginated", field: "page", meta: {}}, {code: "not_paginated", field: "per_page", meta: {}}])
      end
    end

    context "with cursor pagination parameters" do
      subject { get_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates", {limit: 1, after: "x"}) }

      it "returns a bad request error for each parameter" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "not_paginated", field: "limit", meta: {}}, {code: "not_paginated", field: "after", meta: {}}])
      end
    end

    context "with offset pagination parameters and an unknown rate card" do
      subject { get_with_token(organization, "/api/v2/rate_cards/unknown/rates", {page: 2}) }

      it "rejects the pagination parameters first" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_pagination_parameter")
      end
    end

    context "with more rates than a default page" do
      # Scheduled one after the other, since a rate must start after the active one.
      let(:scheduled_rates) do
        (1..25).map { |days| create(:rate_card_rate, organization:, rate_card:, effective_from: rate.effective_from + days.days) }
      end

      before { scheduled_rates }

      it "returns every rate, latest effective first, without pagination metadata" do
        subject

        expect(json[:rates].map { it[:lago_id] }).to eq([*scheduled_rates.reverse.map(&:id), rate.id])
        expect(json).not_to have_key(:meta)
      end
    end
  end

  describe "DELETE /api/v2/rate_cards/:rate_card_id/rates/:code" do
    subject { delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{rate.code}") }

    context "when the rate is pending" do
      let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.from_now.beginning_of_day) }

      it "deletes the rate" do
        expect { subject }.to change { rate.reload.discarded? }.from(false).to(true)
        expect(response).to have_http_status(:success)
        expect(json[:rate][:deleted_at]).to eq(rate.deleted_at.iso8601(6))
      end
    end

    context "when the rate is active" do
      let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: 1.day.ago.beginning_of_day) }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
      end
    end
  end
end
