# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::RateCards::Create do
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
  let(:product) { create(:product, organization:) }
  let(:input) do
    {
      productId: product.id,
      name: "Growth USD",
      code: "growth_usd",
      currency: "USD",
      billingTiming: "arrears"
    }
  end
  let(:mutation) do
    <<-GQL
      mutation($input: CreateRateCardInput!) {
        createRateCard(input: $input) {
          id name code currency billingTiming proration regroupPaidFees
          product { id }
          taxes { id code rate }
          ratesCount
          activeRate { id }
        }
      }
    GQL
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:membership, refind: true) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "rate_cards:create"

  it "creates a rate card without rates" do
    result_data = execution["data"]["createRateCard"]

    expect(result_data["id"]).to be_present
    expect(result_data["name"]).to eq("Growth USD")
    expect(result_data["currency"]).to eq("USD")
    expect(result_data["proration"]).to eq(false) # omitted -> column default
    expect(result_data["regroupPaidFees"]).to be_nil # omitted -> null (standalone)
    expect(result_data["product"]["id"]).to eq(product.id)
    expect(result_data["taxes"]).to eq([])
    expect(result_data["ratesCount"]).to eq(0)
    expect(result_data["activeRate"]).to be_nil
  end

  context "with taxes" do
    let(:tax1) { create(:tax, organization:) }
    let(:tax2) { create(:tax, organization:) }

    before { input[:taxCodes] = [tax1.code, tax2.code] }

    it "applies and returns the taxes" do
      result_data = execution["data"]["createRateCard"]

      expect(result_data["taxes"].pluck("code")).to match_array([tax1.code, tax2.code])
    end

    context "when a tax belongs to another organization" do
      let(:other_tax) { create(:tax, organization: create(:organization)) }

      before { input[:taxCodes] = [other_tax.code] }

      it "returns a not found error" do
        expect_graphql_error(result: execution, message: "Resource not found")
      end
    end
  end

  context "with nested rates" do
    let(:input) do
      {
        productId: product.id,
        name: "Growth USD",
        code: "growth_usd",
        currency: "USD",
        rates: [
          {
            code: "launch_price",
            effectiveFrom: 1.minute.ago.beginning_of_day.iso8601,
            rateModel: "standard",
            rateProperties: {amount: "10"},
            billingIntervalUnit: "month"
          }
        ]
      }
    end

    it "creates the rate card with its rates in one call" do
      result_data = execution["data"]["createRateCard"]

      expect(result_data["ratesCount"]).to eq(1)
      expect(result_data["activeRate"]["id"]).to be_present
    end

    context "with a first rate dated in the past or without a date" do
      let(:mutation) do
        <<-GQL
          mutation($input: CreateRateCardInput!) {
            createRateCard(input: $input) { id ratesCount activeRate { effectiveFrom } }
          }
        GQL
      end

      around { |example| travel_to(Time.utc(2026, 12, 7, 12)) { example.run } }

      context "when effectiveFrom of the first rate is omitted" do
        before { input[:rates][0].delete(:effectiveFrom) }

        it "creates the first rate at the minimum date" do
          result_data = execution["data"]["createRateCard"]

          expect(result_data["ratesCount"]).to eq(1)
          expect(result_data["activeRate"]["effectiveFrom"]).to eq("1970-01-01T00:00:00Z")
        end
      end

      context "when the first rate is dated in the past" do
        before { input[:rates][0][:effectiveFrom] = "2026-01-01T00:00:00Z" }

        it "keeps its past effectiveFrom" do
          expect(execution["data"]["createRateCard"]["activeRate"]["effectiveFrom"]).to eq("2026-01-01T00:00:00Z")
        end
      end

      context "when a second rate is dated in the past" do
        before do
          input[:rates] << {
            code: "later_price",
            effectiveFrom: "2026-12-01T00:00:00Z",
            rateModel: "standard",
            rateProperties: {amount: "12"},
            billingIntervalUnit: "month"
          }
        end

        it "refuses it and creates no card" do
          expect { execution }.not_to change(RateCard, :count)
          expect_unprocessable_entity(execution, details: {"rates[1].effectiveFrom": ["must_not_be_before_today"]})
        end
      end
    end
  end
end
