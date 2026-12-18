# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Coupons::Create do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permission) { "coupons:create" }
  let(:expiration_at) { Time.current + 3.days }
  let(:plan) { create(:plan, organization: membership.organization) }
  let(:billable_metric) { create(:billable_metric, organization: membership.organization) }
  let(:mutation) do
    <<-GQL
      mutation($input: CreateCouponInput!) {
        createCoupon(input: $input) {
          id,
          name,
          code,
          description,
          amountCents,
          amountCurrency,
          expiration,
          expirationAt,
          status,
          limitedPlans,
          plans {
            id
          },
          reusable
        }
      }
    GQL
  end

  let_it_be(:membership) { create_default(:membership) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "coupons:create"

  it "creates a coupon" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: membership.organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          name: "Super Coupon",
          code: "free-beer",
          description: "This is a description",
          couponType: "fixed_amount",
          frequency: "once",
          amountCents: 5000,
          amountCurrency: "EUR",
          expiration: "time_limit",
          expirationAt: expiration_at.iso8601,
          reusable: false,
          appliesTo: {
            planIds: [plan.id]
          }
        }
      }
    )

    result_data = result["data"]["createCoupon"]

    expect(result_data["id"]).to be_present
    expect(result_data["name"]).to eq("Super Coupon")
    expect(result_data["code"]).to eq("free-beer")
    expect(result_data["description"]).to eq("This is a description")
    expect(result_data["amountCents"]).to eq("5000")
    expect(result_data["amountCurrency"]).to eq("EUR")
    expect(result_data["expiration"]).to eq("time_limit")
    expect(result_data["expirationAt"]).to eq expiration_at.iso8601
    expect(result_data["status"]).to eq("active")
    expect(result_data["reusable"]).to eq(false)
    expect(result_data["limitedPlans"]).to eq(true)
    expect(result_data["plans"].first["id"]).to eq(plan.id)
  end

  context "with billable metric limitations" do
    let(:mutation) do
      <<-GQL
      mutation($input: CreateCouponInput!) {
        createCoupon(input: $input) {
          id,
          name,
          code,
          amountCents,
          amountCurrency,
          expiration,
          expirationAt,
          status,
          limitedBillableMetrics,
          billableMetrics {
            id
          },
          reusable
        }
      }
      GQL
    end

    it "creates a coupon" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            name: "Super Coupon",
            code: "free-beer",
            couponType: "fixed_amount",
            frequency: "once",
            amountCents: 5000,
            amountCurrency: "EUR",
            expiration: "time_limit",
            expirationAt: expiration_at.iso8601,
            reusable: false,
            appliesTo: {
              billableMetricIds: [billable_metric.id]
            }
          }
        }
      )

      result_data = result["data"]["createCoupon"]

      expect(result_data["id"]).to be_present
      expect(result_data["name"]).to eq("Super Coupon")
      expect(result_data["code"]).to eq("free-beer")
      expect(result_data["amountCents"]).to eq("5000")
      expect(result_data["amountCurrency"]).to eq("EUR")
      expect(result_data["expiration"]).to eq("time_limit")
      expect(result_data["expirationAt"]).to eq expiration_at.iso8601
      expect(result_data["status"]).to eq("active")
      expect(result_data["reusable"]).to eq(false)
      expect(result_data["limitedBillableMetrics"]).to eq(true)
      expect(result_data["billableMetrics"].first["id"]).to eq(billable_metric.id)
    end
  end

  context "with fee type limitations" do
    let(:mutation) do
      <<-GQL
      mutation($input: CreateCouponInput!) {
        createCoupon(input: $input) {
          id,
          name,
          code,
          limitedFeeTypes,
          feeTypes
        }
      }
      GQL
    end

    it "creates a coupon" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            name: "Super Coupon",
            code: "free-beer",
            couponType: "fixed_amount",
            frequency: "once",
            amountCents: 5000,
            amountCurrency: "EUR",
            expiration: "no_expiration",
            appliesTo: {
              feeTypes: ["subscription"]
            }
          }
        }
      )

      result_data = result["data"]["createCoupon"]

      expect(result_data["id"]).to be_present
      expect(result_data["limitedFeeTypes"]).to eq(true)
      expect(result_data["feeTypes"]).to eq(["subscription"])
    end

    it "refuses fee types combined with billable metrics" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            name: "Super Coupon",
            code: "free-beer",
            couponType: "fixed_amount",
            frequency: "once",
            amountCents: 5000,
            amountCurrency: "EUR",
            expiration: "no_expiration",
            appliesTo: {
              billableMetricIds: [billable_metric.id],
              feeTypes: ["subscription"]
            }
          }
        }
      )

      expect_graphql_error(result:, message: "only_one_limitation_type_per_coupon_allowed")
      expect(Coupon.find_by(code: "free-beer")).to be_nil
    end
  end

  context "with an expiration date" do
    it "creates a coupon" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: membership.organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            name: "Super Coupon",
            code: "free-beer",
            couponType: "fixed_amount",
            frequency: "once",
            amountCents: 5000,
            amountCurrency: "EUR",
            expiration: "time_limit",
            expirationAt: expiration_at.iso8601
          }
        }
      )

      result_data = result["data"]["createCoupon"]

      expect(result_data["id"]).to be_present
      expect(result_data["name"]).to eq("Super Coupon")
      expect(result_data["code"]).to eq("free-beer")
      expect(result_data["amountCents"]).to eq("5000")
      expect(result_data["amountCurrency"]).to eq("EUR")
      expect(result_data["expiration"]).to eq("time_limit")
      expect(result_data["expirationAt"]).to eq(expiration_at.iso8601)
      expect(result_data["status"]).to eq("active")
    end
  end
end
