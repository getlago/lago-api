# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::RateCardRates::Update do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:required_permission) { "rate_cards:update" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:rate_card) { create(:rate_card, organization:) }
  let(:rate_card_rate) do
    create(:rate_card_rate, organization:, rate_card:, effective_from: 1.month.from_now.beginning_of_day)
  end

  let(:input) { {id: rate_card_rate.id, rateProperties: {amount: "25"}} }

  let(:mutation) do
    <<-GQL
      mutation($input: UpdateRateCardRateInput!) {
        updateRateCardRate(input: $input) {
          id rateProperties { amount } status effectiveFrom
        }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "rate_cards:update"

  it "updates the rate" do
    result_data = execution["data"]["updateRateCardRate"]

    expect(result_data["id"]).to eq(rate_card_rate.id)
    expect(result_data["rateProperties"]).to eq("amount" => "25")
  end

  it "replans the cards using the rate after commit" do
    expect { execution }.to have_enqueued_job_after_commit(RateCardRates::ApplyRateChangeJob).with(rate_card_rate.id)
  end

  context "when moving an advance rate using a fractional offset datetime" do
    let(:rate_card) { create(:rate_card, :advance, organization:) }
    let(:input) { {id: rate_card_rate.id, effectiveFrom: "2027-01-01T00:00:00.123456+09:00"} }

    around { |example| travel_to(Time.utc(2026, 11, 1)) { example.run } }

    it "stores the exact instant and returns it at GraphQL's existing seconds precision" do
      # 2027-01-01 00:00:00.123456 minus 9h is 2026-12-31 15:00:00.123456 UTC.
      # Resubmitting the response would drop the stored fractional seconds.
      expect(execution["data"]["updateRateCardRate"]["effectiveFrom"]).to eq("2026-12-31T15:00:00Z")
      expect(rate_card_rate.reload.effective_from).to eq(Time.iso8601("2026-12-31T15:00:00.123456Z"))
    end
  end

  context "when no attribute changes" do
    let(:input) { {id: rate_card_rate.id, rateProperties: {amount: "10"}} }

    it "updates the rate without replanning the cards using it" do
      expect { execution }.to have_enqueued_job_after_commit(SendWebhookJob).with("rate_card_rate.updated", rate_card_rate)
        .and not_have_enqueued_job(RateCardRates::ApplyRateChangeJob)
      expect(execution["data"]["updateRateCardRate"]["rateProperties"]).to eq("amount" => "10")
    end
  end

  context "when the rate belongs to another organization" do
    let(:rate_card_rate) { create(:rate_card_rate) }

    it "returns a not found error" do
      expect_graphql_error(result: execution, message: "Resource not found")
    end
  end
end
