# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::RateCardRates::Create do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let(:required_permission) { "rate_cards:create" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:rate_card) { create(:rate_card, organization:) }

  let(:input) do
    {
      code: "gql_rate", rateCardId: rate_card.id,
      effectiveFrom: 1.month.from_now.beginning_of_day.iso8601,
      rateModel: "standard",
      rateProperties: {amount: "10"},
      billingIntervalUnit: "month"
    }
  end

  let(:mutation) do
    <<-GQL
      mutation($input: CreateRateCardRateInput!) {
        createRateCardRate(input: $input) {
          id status rateModel billingIntervalUnit
        }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "rate_cards:create"

  it "adds a pending rate to the card" do
    result_data = execution["data"]["createRateCardRate"]

    expect(result_data["id"]).to be_present
    expect(result_data["status"]).to eq("pending")
    expect(result_data["rateModel"]).to eq("standard")
  end

  context "with pricingGroupKeys in the rate properties" do
    let(:input) { super().merge(rateProperties: {amount: "10", pricingGroupKeys: ["region"]}) }

    it "rejects the field before creating a rate" do
      expect { execution }.not_to change(RateCardRate, :count)
      expect(execution.fetch("errors").first.dig("extensions", "problems").first.fetch("path")).to eq(%w[rateProperties pricingGroupKeys])
    end
  end

  context "with graduated tiers" do
    let(:input) do
      super().merge(
        rateModel: "graduated",
        rateProperties: {
          graduatedRanges: [
            {toValue: "10", flatAmount: "0", perUnitAmount: "1"},
            {toValue: nil, flatAmount: "0", perUnitAmount: "0.5"}
          ]
        }
      )
    end

    let(:mutation) do
      <<-GQL
        mutation($input: CreateRateCardRateInput!) {
          createRateCardRate(input: $input) {
            id rateProperties { graduatedRanges { toValue flatAmount perUnitAmount } }
          }
        }
      GQL
    end

    it "takes and returns tiers by their upper bound" do
      ranges = execution["data"]["createRateCardRate"]["rateProperties"]["graduatedRanges"]

      expect(ranges.map { it["toValue"] }).to eq(["10", nil])
    end
  end

  describe "effective date of the first rate" do
    let(:mutation) do
      <<-GQL
        mutation($input: CreateRateCardRateInput!) {
          createRateCardRate(input: $input) { id effectiveFrom }
        }
      GQL
    end

    around { |example| travel_to(Time.utc(2026, 12, 7, 12)) { example.run } }

    context "when an arrears rate starts at midnight in an offset on a different UTC date" do
      let(:input) { super().merge(effectiveFrom: "2027-01-01T00:00:00+09:00") }
      let(:rate_query) do
        <<~GQL
          query($id: ID!) {
            rateCardRate(id: $id) { effectiveFrom }
          }
        GQL
      end

      it "returns the saved UTC midnight from both the mutation and the query" do
        rate = execution["data"]["createRateCardRate"]
        # 2027-01-01 00:00 minus 9h is 2026-12-31 15:00 UTC; take that day's midnight.
        expect(rate["effectiveFrom"]).to eq("2026-12-31T00:00:00Z")

        readback = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: "rate_cards:view",
          query: rate_query,
          variables: {id: rate["id"]}
        )

        expect(readback["data"]["rateCardRate"]["effectiveFrom"]).to eq("2026-12-31T00:00:00Z")
      end
    end

    context "when the server runs in Europe/Paris and receives a date without a time" do
      let(:input) { super().merge(effectiveFrom: "2027-01-01") }

      around do |example|
        original_timezone = ENV["TZ"]
        ENV["TZ"] = "Europe/Paris"
        example.run
      ensure
        ENV["TZ"] = original_timezone
      end

      it "takes UTC midnight after the scalar parses the date at server-local midnight" do
        # Paris midnight minus 1h is 2026-12-31 23:00 UTC; take that day's midnight.
        expect(execution["data"]["createRateCardRate"]["effectiveFrom"]).to eq("2026-12-31T00:00:00Z")
      end
    end

    context "when effectiveFrom is omitted on an empty card" do
      let(:input) { super().except(:effectiveFrom) }

      it "creates the rate at the minimum date" do
        expect(execution["data"]["createRateCardRate"]["effectiveFrom"]).to eq("1970-01-01T00:00:00Z")
      end
    end

    context "when effectiveFrom is null on an empty card" do
      let(:input) { super().merge(effectiveFrom: nil) }

      it "creates the rate at the minimum date" do
        expect(execution["data"]["createRateCardRate"]["effectiveFrom"]).to eq("1970-01-01T00:00:00Z")
      end
    end

    context "when effectiveFrom is in the past on an empty card" do
      let(:input) { super().merge(effectiveFrom: "2026-01-01T00:00:00Z") }

      it "keeps the date as sent" do
        expect(execution["data"]["createRateCardRate"]["effectiveFrom"]).to eq("2026-01-01T00:00:00Z")
      end
    end

    context "when effectiveFrom is before 1970" do
      let(:input) { super().merge(effectiveFrom: "1969-12-31T00:00:00Z") }

      it "returns a validation error and creates no rate" do
        expect_unprocessable_entity(execution, details: {effectiveFrom: ["must_not_be_before_minimum_date"]})
        expect(rate_card.rates.count).to eq(0)
      end
    end

    context "when the card already has a rate" do
      let(:input) { super().except(:effectiveFrom) }

      before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1)) }

      it "requires effectiveFrom" do
        expect_unprocessable_entity(execution, details: {effectiveFrom: ["value_is_mandatory"]})
        expect(rate_card.rates.count).to eq(1)
      end
    end
  end

  context "when the rate card belongs to another organization" do
    let(:rate_card) { create(:rate_card) }

    it "returns a not found error" do
      expect_graphql_error(result: execution, message: "Resource not found")
    end
  end
end
