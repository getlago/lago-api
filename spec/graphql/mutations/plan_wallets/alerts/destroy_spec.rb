# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::Alerts::Destroy do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: alert_id}}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid", currency: "USD") }

  let(:required_permission) { "plans:update" }
  let(:alert) { create(:plan_wallet_alert, organization:, plan_wallet:, code: "low_balance", name: "Low balance") }
  let(:alert_id) { alert.id }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyPlanWalletAlertInput!) {
        destroyPlanWalletAlert(input: $input) {
          id walletId code name alertType
          thresholds { code value recurring notifyOn }
        }
      }
    GQL
  end

  before do
    create(:catalog_wallet_alert_threshold, :template, organization: alert.organization, plan_wallet_alert: alert, code: "low", value: 10_000)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "deletes the alert for good with its thresholds and returns it" do
    expect(execution["data"]["destroyPlanWalletAlert"]).to eq(
      "id" => alert.id,
      "walletId" => plan_wallet.id,
      "code" => "low_balance",
      "name" => "Low balance",
      "alertType" => "balance",
      "thresholds" => []
    )
    expect(UsageMonitoring::PlanWalletAlert.where(id: alert.id)).to be_empty
    expect(UsageMonitoring::CatalogWalletAlertThreshold.where(plan_wallet_alert_id: alert.id)).to be_empty
  end

  context "when the alert is already deleted" do
    before do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {id: alert_id}}
      )
    end

    it "returns a not found error" do
      expect_not_found(execution, details: {alert: ["not_found"]})
    end
  end

  context "when the alert belongs to another organization" do
    let(:alert) { create(:plan_wallet_alert) }

    it "returns a not found error and keeps the alert" do
      expect_not_found(execution, details: {alert: ["not_found"]})
      expect(UsageMonitoring::PlanWalletAlert.where(id: alert.id)).to exist
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end
end
