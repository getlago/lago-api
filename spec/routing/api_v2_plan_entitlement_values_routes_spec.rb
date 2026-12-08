# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API v2 plan entitlement value routes" do
  def recognize(path, method)
    Rails.application.routes.recognize_path(path, method:).slice(:controller, :action, :plan_code, :code, :feature_code, :privilege_code)
  end

  %i[put patch].each do |method|
    it "routes #{method.upcase} of one value to the plan entitlements controller" do
      expect(recognize("/api/v2/plans/premium/entitlements/seats/values/max", method)).to eq(
        controller: "api/v2/plans/entitlements", action: "update_value",
        plan_code: "premium", feature_code: "seats", privilege_code: "max"
      )
    end

    it "keeps the dots and slashes of the codes on #{method.upcase}" do
      expect(recognize("/api/v2/plans/a.b/entitlements/seats/v2/values/max.users", method)).to eq(
        controller: "api/v2/plans/entitlements", action: "update_value",
        plan_code: "a.b", feature_code: "seats/v2", privilege_code: "max.users"
      )
    end
  end

  # The greedy :plan_code would otherwise read these paths as the phase 1 merge or the plan wallets.
  it "routes a PATCH with the privilege code entitlements to the value, not to the merge" do
    expect(recognize("/api/v2/plans/p/entitlements/f/values/entitlements", :patch)).to eq(
      controller: "api/v2/plans/entitlements", action: "update_value",
      plan_code: "p", feature_code: "f", privilege_code: "entitlements"
    )
  end

  it "routes a PUT with the privilege code wallets/x to the value, not to the plan wallets" do
    expect(recognize("/api/v2/plans/p/entitlements/f/values/wallets/x", :put)).to eq(
      controller: "api/v2/plans/entitlements", action: "update_value",
      plan_code: "p", feature_code: "f", privilege_code: "wallets/x"
    )
  end

  it "keeps routing the applied rate cards first" do
    expect(recognize("/api/v2/plans/p/entitlements/applied_rate_cards/x/values/max", :put)).to eq(
      controller: "api/v2/plan_rate_cards", action: "update",
      plan_code: "p/entitlements", code: "x/values/max"
    )
  end

  it "keeps routing the phase 1 merge" do
    expect(recognize("/api/v2/plans/p/entitlements", :patch)).to eq(
      controller: "api/v2/plans/legacy_entitlements", action: "update", plan_code: "p"
    )
  end
end
