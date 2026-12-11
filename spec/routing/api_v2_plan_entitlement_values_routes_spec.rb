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

  it "routes the DELETE of one value to the plan entitlements controller" do
    expect(recognize("/api/v2/plans/premium/entitlements/seats/values/max", :delete)).to eq(
      controller: "api/v2/plans/entitlements", action: "destroy_value",
      plan_code: "premium", feature_code: "seats", privilege_code: "max"
    )
  end

  it "keeps the dots and slashes of the codes on DELETE" do
    expect(recognize("/api/v2/plans/a.b/entitlements/seats/v2/values/max.users", :delete)).to eq(
      controller: "api/v2/plans/entitlements", action: "destroy_value",
      plan_code: "a.b", feature_code: "seats/v2", privilege_code: "max.users"
    )
  end

  # The phase 1 privilege destroy is drawn first: a privilege code starting with values/ stays a privilege removal.
  it "keeps routing a phase 1 privilege DELETE with a privilege code starting with values/ to the legacy controller" do
    expect(recognize("/api/v2/plans/p/entitlements/seats/privileges/values/max", :delete)).to eq(
      controller: "api/v2/plans/legacy_entitlements", action: "destroy_privilege",
      plan_code: "p", code: "seats", privilege_code: "values/max"
    )
  end

  # Documented trade-offs of drawing the phase 1 privilege destroy first.
  it "routes a DELETE whose feature code contains /privileges/ and ends in /values/x to the legacy privilege destroy" do
    expect(recognize("/api/v2/plans/p/entitlements/a/privileges/b/values/max", :delete)).to eq(
      controller: "api/v2/plans/legacy_entitlements", action: "destroy_privilege",
      plan_code: "p", code: "a", privilege_code: "b/values/max"
    )
  end

  it "routes a DELETE whose privilege code contains privileges/ to the legacy privilege destroy" do
    expect(recognize("/api/v2/plans/p/entitlements/seats/values/privileges/max", :delete)).to eq(
      controller: "api/v2/plans/legacy_entitlements", action: "destroy_privilege",
      plan_code: "p", code: "seats/values", privilege_code: "max"
    )
  end

  it "routes a DELETE whose feature code contains /values/ to the value destroy" do
    expect(recognize("/api/v2/plans/p/entitlements/a/values/b/values/max", :delete)).to eq(
      controller: "api/v2/plans/entitlements", action: "destroy_value",
      plan_code: "p", feature_code: "a/values/b", privilege_code: "max"
    )
  end

  it "routes the feature DELETE to the native controller" do
    expect(recognize("/api/v2/plans/p/entitlements/seats", :delete)).to eq(
      controller: "api/v2/plans/entitlements", action: "destroy", plan_code: "p", code: "seats"
    )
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

  describe "POST of the collection" do
    it "routes to the plan entitlements controller, without a feature code" do
      expect(recognize("/api/v2/plans/premium/entitlements", :post)).to eq(
        controller: "api/v2/plans/entitlements", action: "create", plan_code: "premium"
      )
    end

    it "keeps the dots of the plan code" do
      expect(recognize("/api/v2/plans/a.b/entitlements", :post)).to eq(
        controller: "api/v2/plans/entitlements", action: "create", plan_code: "a.b"
      )
    end

    it "reads a plan code ending in entitlements greedily" do
      expect(recognize("/api/v2/plans/x/entitlements/entitlements", :post)).to eq(
        controller: "api/v2/plans/entitlements", action: "create", plan_code: "x/entitlements"
      )
    end

    it "keeps routing the applied rate cards create" do
      expect(recognize("/api/v2/plans/p/entitlements/applied_rate_cards", :post)).to eq(
        controller: "api/v2/plan_rate_cards", action: "create", plan_code: "p/entitlements"
      )
    end

    it "keeps routing the plan wallets create" do
      expect(recognize("/api/v2/plans/p/wallets", :post)).to eq(
        controller: "api/v2/plan_wallets", action: "create", plan_code: "p"
      )
    end
  end

  it "keeps routing the phase 1 merge" do
    expect(recognize("/api/v2/plans/p/entitlements", :patch)).to eq(
      controller: "api/v2/plans/legacy_entitlements", action: "update", plan_code: "p"
    )
  end
end
