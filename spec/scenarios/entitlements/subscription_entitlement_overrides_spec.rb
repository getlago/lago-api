# frozen_string_literal: true

require "rails_helper"

describe "Override the entitlements of a subscription through API v1", :premium do
  let(:organization) { create(:organization, webhook_url: nil) }

  before do
    create_or_update_customer({external_id: "cust", currency: "USD"})

    create_feature("seats", [{code: "max", value_type: "integer"}, {code: "admins", value_type: "integer"}])
    create_feature("sso", [{code: "domains", value_type: "string"}])
    create_feature("storage", [{code: "tier", value_type: "select", config: {select_options: %w[small large]}}])

    create_plan({name: "Pro", code: "pro", interval: "monthly", amount_cents: 0, amount_currency: "USD", pay_in_advance: false})
    api_call do
      post_with_token(organization, "/api/v1/plans/pro/entitlements", {entitlements: {seats: {max: 10, admins: 2}, sso: {domains: "a.com"}}})
    end

    create_subscription({external_customer_id: "cust", external_id: "sub", plan_code: "pro"})
  end

  def create_feature(code, privileges)
    api_call { post_with_token(organization, "/api/v1/features", {feature: {code:, name: code.titleize, privileges:}}) }
  end

  def update_subscription_entitlements(entitlements, **)
    api_call(**) { patch_with_token(organization, "/api/v1/subscriptions/sub/entitlements", {entitlements:}) }
  end

  def remove_subscription_feature(code)
    api_call { delete_with_token(organization, "/api/v1/subscriptions/sub/entitlements/#{code}") }
  end

  def remove_subscription_privilege(code, privilege_code)
    api_call { delete_with_token(organization, "/api/v1/subscriptions/sub/entitlements/#{code}/privileges/#{privilege_code}") }
  end

  # Each effective entitlement of the subscription: {feature => {privilege => [value, plan value, override value]}}.
  def subscription_entitlements
    json = api_call { get_with_token(organization, "/api/v1/subscriptions/sub/entitlements") }

    json[:entitlements].to_h do |entitlement|
      [entitlement[:code], entitlement[:privileges].to_h { [it[:code], [it[:value], it[:plan_value], it[:override_value]]] }]
    end
  end

  # The values of the plan itself, which no subscription write may change.
  def plan_values
    json = api_call { get_with_token(organization, "/api/v1/plans/pro/entitlements") }

    json[:entitlements].to_h do |entitlement|
      [entitlement[:code], entitlement[:privileges].to_h { [it[:code], it[:value]] }]
    end
  end

  it "overrides, removes and restores plan entitlements, and adds subscription-only ones" do
    # The subscription starts with the plan entitlements.
    expect(subscription_entitlements).to eq(
      "seats" => {"max" => [10, 10, nil], "admins" => [2, 2, nil]},
      "sso" => {"domains" => ["a.com", "a.com", nil]}
    )

    # Override one privilege: the other keeps the plan value.
    update_subscription_entitlements({seats: {max: 50}})
    expect(subscription_entitlements["seats"]).to eq("max" => [50, 10, 50], "admins" => [2, 2, nil])

    # Set the override back to the plan value: the override is dropped.
    update_subscription_entitlements({seats: {max: 10}})
    expect(subscription_entitlements["seats"]).to eq("max" => [10, 10, nil], "admins" => [2, 2, nil])

    # A null privilege value is refused and changes nothing.
    update_subscription_entitlements({seats: {max: nil}}, raise_on_error: false, perform_jobs: false)
    expect(response).to have_http_status(:unprocessable_content)
    expect(subscription_entitlements["seats"]).to eq("max" => [10, 10, nil], "admins" => [2, 2, nil])

    # Remove one privilege of a plan feature, then the whole other feature.
    remove_subscription_privilege("seats", "admins")
    remove_subscription_feature("sso")
    expect(subscription_entitlements).to eq("seats" => {"max" => [10, 10, nil]})

    # Writing a removed privilege or feature again brings it back.
    update_subscription_entitlements({seats: {admins: 5}, sso: {domains: "b.com"}})
    expect(subscription_entitlements).to eq(
      "seats" => {"max" => [10, 10, nil], "admins" => [5, 2, 5]},
      "sso" => {"domains" => ["b.com", "a.com", "b.com"]}
    )

    # A privilege added to the feature later has no value until the subscription sets one.
    api_call do
      patch_with_token(organization, "/api/v1/features/seats", {feature: {privileges: [
        {code: "max", value_type: "integer"}, {code: "admins", value_type: "integer"}, {code: "viewers", value_type: "integer"}
      ]}})
    end
    update_subscription_entitlements({seats: {viewers: 3}})
    expect(subscription_entitlements["seats"]).to eq("max" => [10, 10, nil], "admins" => [5, 2, 5], "viewers" => [3, nil, 3])

    # A feature the plan does not grant is added to the subscription only.
    update_subscription_entitlements({storage: {tier: "large"}})
    expect(subscription_entitlements["storage"]).to eq("tier" => ["large", nil, "large"])

    # A later plan change reaches the values the subscription does not override.
    api_call { patch_with_token(organization, "/api/v1/plans/pro/entitlements", {entitlements: {seats: {max: 20, admins: 4}}}) }
    expect(subscription_entitlements["seats"]).to eq("max" => [20, 20, nil], "admins" => [5, 4, 5], "viewers" => [3, nil, 3])

    # Removing a subscription-only feature deletes it, and the plan never changed through the subscription.
    remove_subscription_feature("storage")
    expect(subscription_entitlements.keys).to match_array(%w[seats sso])
    expect(plan_values).to eq("seats" => {"max" => 20, "admins" => 4}, "sso" => {"domains" => "a.com"})
  end
end
