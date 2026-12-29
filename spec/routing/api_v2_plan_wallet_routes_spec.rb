# frozen_string_literal: true

require "rails_helper"

describe "API v2 plan wallet routes" do
  def recognize(path, method)
    Rails.application.routes.recognize_path("/api/v2/plans/#{path}", method:).except(:format)
  end

  %w[applied_rate_cards entitlements wallets].each do |wallet_code|
    context "with a wallet coded #{wallet_code}" do
      {get: "show", put: "update", delete: "destroy"}.each do |method, action|
        it "routes the #{method.upcase} of the wallet to the plan wallets" do
          expect(recognize("p/wallets/#{wallet_code}", method))
            .to eq(controller: "api/v2/plan_wallets", action:, plan_code: "p", code: wallet_code)
        end
      end

      %w[alerts credit_allocations].each do |child|
        {get: "index", post: "create"}.each do |method, action|
          it "routes the #{method.upcase} of its #{child} to them" do
            expect(recognize("p/wallets/#{wallet_code}/#{child}", method))
              .to eq(controller: "api/v2/plan_wallets/#{child}", action:, plan_code: "p", wallet_code:)
          end
        end

        {get: "show", put: "update", delete: "destroy"}.each do |method, action|
          it "routes the #{method.upcase} of one of its #{child} to them" do
            expect(recognize("p/wallets/#{wallet_code}/#{child}/c", method))
              .to eq(controller: "api/v2/plan_wallets/#{child}", action:, plan_code: "p", wallet_code:, code: "c")
          end
        end
      end
    end
  end

  it "keeps the dots of the codes" do
    expect(recognize("a.b/wallets/c.d", :get))
      .to eq(controller: "api/v2/plan_wallets", action: "show", plan_code: "a.b", code: "c.d")
    expect(recognize("a.b/wallets/c.d/credit_allocations/e.f", :get))
      .to eq(controller: "api/v2/plan_wallets/credit_allocations", action: "show", plan_code: "a.b", wallet_code: "c.d", code: "e.f")
    expect(recognize("a.b/wallets/c.d/alerts/e.f", :get))
      .to eq(controller: "api/v2/plan_wallets/alerts", action: "show", plan_code: "a.b", wallet_code: "c.d", code: "e.f")
  end

  it "routes a credit allocation coded alerts to the credit allocations" do
    expect(recognize("p/wallets/w/credit_allocations/alerts", :get))
      .to eq(controller: "api/v2/plan_wallets/credit_allocations", action: "show", plan_code: "p", wallet_code: "w", code: "alerts")
  end

  it "routes an alert coded credit_allocations to the alerts" do
    expect(recognize("p/wallets/w/alerts/credit_allocations", :get))
      .to eq(controller: "api/v2/plan_wallets/alerts", action: "show", plan_code: "p", wallet_code: "w", code: "credit_allocations")
  end

  it "routes the list to the plan wallets" do
    expect(recognize("p/wallets", :get)).to eq(controller: "api/v2/plan_wallets", action: "index", plan_code: "p")
  end

  it "keeps a rate card and a feature coded wallets in their own routes" do
    expect(recognize("p/applied_rate_cards/wallets", :get))
      .to eq(controller: "api/v2/plan_rate_cards", action: "show", plan_code: "p", code: "wallets")
    expect(recognize("p/entitlements/wallets", :get))
      .to eq(controller: "api/v2/plans/entitlements", action: "show", plan_code: "p", code: "wallets")
  end
end
