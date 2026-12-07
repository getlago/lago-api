# frozen_string_literal: true

require "rails_helper"

RSpec.describe "v1 pricing endpoints on a product-catalog organization", type: :request do
  let_it_be(:organization) { create_default(:organization, feature_flags: ["product_catalog"]) }
  let_it_be(:plan) { create_default(:plan, organization:) }
  let(:feature) { create(:feature, organization:) }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max_users", value_type: "integer") }
  let(:entitlement) { create(:entitlement, organization:, plan:, feature:) }
  let(:entitlement_value) { create(:entitlement_value, entitlement:, privilege:, organization:, value: "10") }
  let(:subscription) { create(:subscription, organization:, plan:, external_id: "sub_entitlements") }
  let(:subscription_entitlement) { create(:entitlement, organization:, plan: nil, subscription:, feature:) }
  let(:subscription_entitlement_value) do
    create(:entitlement_value, entitlement: subscription_entitlement, privilege:, organization:, value: "10")
  end

  it "rejects legacy pricing fields on plan creation" do
    post_with_token(organization, "/api/v1/plans", {plan: {name: "Legacy", code: "legacy", interval: "monthly", amount_cents: 100, amount_currency: "USD", pay_in_advance: false}})

    expect(response).to have_http_status(:unprocessable_content)
    expect(json[:error_details]).to eq({interval: %w[legacy_billing_disabled]})
  end

  it "rejects legacy pricing fields on plan update but accepts the others" do
    put_with_token(organization, "/api/v1/plans/#{plan.code}", {plan: {amount_cents: 100}})
    expect(response).to have_http_status(:unprocessable_content)
    expect(json[:error_details]).to eq({amount_cents: %w[legacy_billing_disabled]})

    put_with_token(organization, "/api/v1/plans/#{plan.code}", {plan: {name: "Renamed"}})
    expect(response).to have_http_status(:success)
    expect(json[:plan][:name]).to eq("Renamed")
  end

  it "allows deleting a catalog plan" do
    delete_with_token(organization, "/api/v1/plans/#{plan.code}")

    expect(response).to have_http_status(:success)
  end

  it "rejects plan overrides on subscriptions", :premium do
    customer = create(:customer, organization:)
    legacy_plan = create(:plan, organization:)

    post_with_token(organization, "/api/v1/subscriptions", {subscription: {external_customer_id: customer.external_id, external_id: "sub_ovr", plan_code: legacy_plan.code, plan_overrides: {amount_cents: 5000}}})

    expect(response).to have_http_status(:unprocessable_content)
    expect(json[:error_details]).to eq({plan_overrides: %w[legacy_billing_disabled]})
  end

  it "hides legacy plans from the v2 catalog surface" do
    legacy_plan = create(:plan, organization:)

    get_with_token(organization, "/api/v2/plans/#{legacy_plan.code}")
    expect(response).to be_v2_not_found_error("plan")

    put_with_token(organization, "/api/v2/plans/#{legacy_plan.code}", {plan: {name: "x"}})
    expect(response).to be_v2_not_found_error("plan")
  end

  it "rejects nested charges on a pre-migration legacy plan" do
    legacy_plan = create(:plan, organization:)
    metric = create(:billable_metric, organization:)

    put_with_token(organization, "/api/v1/plans/#{legacy_plan.code}", {plan: {charges: [{billable_metric_id: metric.id, charge_model: "standard", properties: {amount: "0.10"}}]}})

    expect(response).to have_http_status(:unprocessable_content)
    expect(json[:error_details]).to eq({charges: %w[legacy_billing_disabled]})
  end

  it "forbids adding a v1 charge to a plan" do
    metric = create(:billable_metric, organization:)
    post_with_token(organization, "/api/v1/plans/#{plan.code}/charges", {charge: {billable_metric_id: metric.id, charge_model: "standard", properties: {amount: "0.10"}}})

    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")
  end

  it "forbids adding a v1 fixed charge to a plan" do
    add_on = create(:add_on, organization:)
    post_with_token(organization, "/api/v1/plans/#{plan.code}/fixed_charges", {fixed_charge: {add_on_id: add_on.id, charge_model: "standard", units: 1, properties: {amount: "10"}}})

    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")
  end

  it "keeps v1 reads open" do
    get_with_token(organization, "/api/v1/plans")

    expect(response).to have_http_status(:success)
  end

  it "forbids the subscription-side write endpoints and keeps their reads open" do
    customer = create(:customer, organization:)
    legacy_plan = create(:plan, organization:)
    subscription = create(:subscription, organization:, customer:, plan: legacy_plan, external_id: "sub_gate")
    charge = create(:standard_charge, organization:, plan: legacy_plan)

    get_with_token(organization, "/api/v1/subscriptions/#{subscription.external_id}/charges")
    expect(response).to have_http_status(:success)

    put_with_token(organization, "/api/v1/subscriptions/#{subscription.external_id}/charges/#{charge.code}", {charge: {invoice_display_name: "x"}})
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")
  end

  it "forbids v1 plan entitlement writes" do
    entitlement_value
    body = {entitlements: {feature.code => {privilege.code => 99}}}

    expect do
      post_with_token(organization, "/api/v1/plans/#{plan.code}/entitlements", body)
      expect(response).to have_http_status(:forbidden)
      expect(json[:code]).to eq("legacy_billing_disabled")

      patch_with_token(organization, "/api/v1/plans/#{plan.code}/entitlements", body)
      expect(response).to have_http_status(:forbidden)
      expect(json[:code]).to eq("legacy_billing_disabled")
    end.to not_change(Entitlement::Entitlement, :count)
      .and not_change(Entitlement::EntitlementValue, :count)

    expect(entitlement_value.reload.value).to eq("10")
  end

  it "forbids deleting v1 plan entitlements and privileges" do
    entitlement_value

    delete_with_token(organization, "/api/v1/plans/#{plan.code}/entitlements/#{feature.code}/privileges/#{privilege.code}")
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")

    delete_with_token(organization, "/api/v1/plans/#{plan.code}/entitlements/#{feature.code}")
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")

    expect(entitlement.reload.deleted_at).to be_nil
    expect(entitlement_value.reload.deleted_at).to be_nil
  end

  it "keeps v1 plan entitlement reads open" do
    entitlement_value

    get_with_token(organization, "/api/v1/plans/#{plan.code}/entitlements")
    expect(response).to have_http_status(:success)
    expect(json[:entitlements].map { it[:code] }).to eq([feature.code])

    get_with_token(organization, "/api/v1/plans/#{plan.code}/entitlements/#{feature.code}")
    expect(response).to have_http_status(:success)
    expect(json[:entitlement][:code]).to eq(feature.code)
  end

  it "forbids v1 subscription entitlement writes" do
    subscription_entitlement_value
    body = {entitlements: {feature.code => {privilege.code => 99}}}

    expect do
      patch_with_token(organization, "/api/v1/subscriptions/#{subscription.external_id}/entitlements", body)
      expect(response).to have_http_status(:forbidden)
      expect(json[:code]).to eq("legacy_billing_disabled")
    end.to not_change(Entitlement::Entitlement, :count)
      .and not_change(Entitlement::EntitlementValue, :count)

    expect(subscription_entitlement_value.reload.value).to eq("10")
  end

  it "forbids deleting v1 subscription entitlements and privileges" do
    subscription_entitlement_value

    delete_with_token(organization, "/api/v1/subscriptions/#{subscription.external_id}/entitlements/#{feature.code}/privileges/#{privilege.code}")
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")

    delete_with_token(organization, "/api/v1/subscriptions/#{subscription.external_id}/entitlements/#{feature.code}")
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")

    expect(subscription_entitlement.reload.deleted_at).to be_nil
    expect(subscription_entitlement_value.reload.deleted_at).to be_nil
    expect(Entitlement::SubscriptionFeatureRemoval.where(subscription:)).to be_empty
  end

  it "keeps v1 subscription entitlement reads open" do
    subscription_entitlement_value

    get_with_token(organization, "/api/v1/subscriptions/#{subscription.external_id}/entitlements")
    expect(response).to have_http_status(:success)
    expect(json[:entitlements].map { it[:code] }).to eq([feature.code])
  end

  # The shared beta route serves the same controller, so it is refused too.
  it "forbids subscription entitlement writes on the shared v2 beta route" do
    subscription_entitlement_value

    patch_with_token(organization, "/api/v2/subscriptions/#{subscription.external_id}/entitlements", {entitlements: {feature.code => {privilege.code => 99}}})
    expect(response).to have_http_status(:forbidden)
    expect(json[:code]).to eq("legacy_billing_disabled")
    expect(subscription_entitlement_value.reload.value).to eq("10")
  end
end
