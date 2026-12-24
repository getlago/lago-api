# frozen_string_literal: true

require "rails_helper"

describe "Invoice preview connections with multi_connection enabled", :premium do
  include_context "with multi connection customer"

  let(:plan) { create(:plan, organization:, code: "monthly", interval: "monthly", amount_cents: 1_000, pay_in_advance: false) }
  let(:advance_plan) { create(:plan, organization:, code: "advance", interval: "monthly", amount_cents: 2_000, pay_in_advance: true) }

  before { organization.update!(premium_integrations: ["preview"]) }

  def preview(params, **kwargs)
    api_call(**kwargs) { post_with_token(organization, "/api/v1/invoices/preview", params) }
  end

  it "previews a new subscription with the requested connections without persisting them" do
    result = nil
    expect {
      result = preview({customer: {external_id: customer.external_id}, plan_code: plan.code, connections: {payment: {code: "gocardless_eu"}}})
    }.not_to change(BillingObjectConnection, :count)

    expect(result[:invoice][:subscriptions].sole[:connections][:payment]).to eq("behavior" => "specific", "code" => "gocardless_eu")

    preview({customer: {external_id: customer.external_id}, plan_code: plan.code, connections: {payment: {code: "unknown"}}}, raise_on_error: false)
    expect(response).to have_http_status(:unprocessable_content)
    expect(json[:error_details][:connections]).to eq(["connection_not_found"])
  end

  it "previews a plan change with the connections the new subscription would carry over" do
    create_subscription({external_customer_id: customer.external_id, external_id: "sub_1", plan_code: plan.code, connections: {payment: {code: "gocardless_eu"}}})

    result = preview({customer: {external_id: customer.external_id}, subscriptions: {external_ids: ["sub_1"], plan_code: advance_plan.code}})

    # A pay-in-advance target plan bills the new subscription right away, so the preview shows it.
    new_subscription = result[:invoice][:subscriptions].find { it[:plan_code] == "advance" }
    expect(new_subscription[:connections][:payment]).to eq("behavior" => "specific", "code" => "gocardless_eu")
    expect(Subscription.where(external_id: "sub_1").count).to eq(1)
  end
end
