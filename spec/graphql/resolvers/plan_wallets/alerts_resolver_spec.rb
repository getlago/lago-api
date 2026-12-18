# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::PlanWallets::AlertsResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {planWalletId: plan_wallet_id, page:, limit:}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid") }
  let_it_be(:balance_alert) do
    create(:plan_wallet_alert, organization:, plan_wallet:, code: "low_balance", name: "Low balance", created_at: 2.minutes.ago)
  end
  let_it_be(:ongoing_balance_alert) do
    create(
      :plan_wallet_alert,
      organization:,
      plan_wallet:,
      alert_type: "ongoing_balance",
      code: "low_ongoing_balance",
      name: nil,
      created_at: 1.minute.ago
    )
  end

  let(:required_permission) { "plans:view" }
  let(:plan_wallet_id) { plan_wallet.id }
  let(:page) { nil }
  let(:limit) { nil }
  let(:query) do
    <<~GQL
      query($planWalletId: ID!, $page: Int, $limit: Int) {
        planWalletAlerts(planWalletId: $planWalletId, page: $page, limit: $limit) {
          collection {
            id walletId code name alertType direction
            thresholds { code value recurring notifyOn }
            createdAt updatedAt
          }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def create_threshold(alert, **attributes)
    create(:catalog_wallet_alert_threshold, :template, organization:, plan_wallet_alert: alert, **attributes)
  end

  before_all do
    # Created recurring first, so the order of the response comes from the sort, not from insertion.
    create_threshold(balance_alert, code: "rec", value: 500, recurring: true)
    create_threshold(balance_alert, code: "critical", value: 1_000)
    create_threshold(balance_alert, code: "low", value: 200)

    # An alert of another wallet is not listed.
    create(:plan_wallet_alert, organization:, plan_wallet: create(:plan_wallet, organization:, catalog_plan:))
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:view"

  it "returns the alerts of the wallet, newest first" do
    response = execution["data"]["planWalletAlerts"]

    expect(response["collection"]).to eq([
      {
        "id" => ongoing_balance_alert.id,
        "walletId" => plan_wallet.id,
        "code" => "low_ongoing_balance",
        "name" => nil,
        "alertType" => "ongoing_balance",
        "direction" => "decreasing",
        "thresholds" => [],
        "createdAt" => ongoing_balance_alert.created_at.iso8601,
        "updatedAt" => ongoing_balance_alert.updated_at.iso8601
      },
      {
        "id" => balance_alert.id,
        "walletId" => plan_wallet.id,
        "code" => "low_balance",
        "name" => "Low balance",
        "alertType" => "balance",
        "direction" => "decreasing",
        # One-time thresholds by value, then the recurring one.
        "thresholds" => [
          {"code" => "low", "value" => "200.0", "recurring" => false, "notifyOn" => ["triggered"]},
          {"code" => "critical", "value" => "1000.0", "recurring" => false, "notifyOn" => ["triggered"]},
          {"code" => "rec", "value" => "500.0", "recurring" => true, "notifyOn" => ["triggered"]}
        ],
        "createdAt" => balance_alert.created_at.iso8601,
        "updatedAt" => balance_alert.updated_at.iso8601
      }
    ])
    expect(response["metadata"]).to eq("currentPage" => 1, "totalCount" => 2)
  end

  it "does not trigger N+1 queries", :bullet do
    create_threshold(ongoing_balance_alert, code: "empty", value: 0)

    collection = execution["data"]["planWalletAlerts"]["collection"]

    expect(collection.map { [it["code"], it["thresholds"].pluck("code")] }).to eq([
      ["low_ongoing_balance", ["empty"]],
      ["low_balance", %w[low critical rec]]
    ])
  end

  context "with pagination" do
    let(:page) { 2 }
    let(:limit) { 1 }

    before { allow(UsageMonitoring::PlanWalletAlertsQuery).to receive(:call).and_call_original }

    it "returns the requested page" do
      response = execution["data"]["planWalletAlerts"]

      expect(response["collection"].pluck("id")).to eq([balance_alert.id])
      expect(response["metadata"]).to eq("currentPage" => 2, "totalCount" => 2)
    end

    it "lists the alerts through the plan wallet alerts query" do
      execution

      expect(UsageMonitoring::PlanWalletAlertsQuery).to have_received(:call).with(
        organization:,
        filters: {plan_wallet_id: plan_wallet.id},
        pagination: {page: 2, limit: 1}
      )
    end
  end

  context "when the wallet does not exist" do
    let(:plan_wallet_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:plan_wallet_id) { create(:plan_wallet_alert).plan_wallet_id }

    it "returns a not found error" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end
end
