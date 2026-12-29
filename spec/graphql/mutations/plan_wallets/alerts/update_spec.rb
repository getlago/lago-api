# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::Alerts::Update do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid", currency: "USD") }

  let(:required_permission) { "plans:update" }
  let(:alert) { create(:plan_wallet_alert, organization:, plan_wallet:, code: "low_balance", name: "Low balance") }
  let(:input) do
    {
      id: alert.id,
      name: "Prepaid running low",
      thresholds: [
        {code: "rec", value: "500", recurring: true},
        {code: "low", value: "5000", notifyOn: %w[triggered resolved]}
      ]
    }
  end
  let(:mutation) do
    <<~GQL
      mutation($input: UpdatePlanWalletAlertInput!) {
        updatePlanWalletAlert(input: $input) {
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

  it "renames the alert and replaces its thresholds" do
    response = execution["data"]["updatePlanWalletAlert"]

    expect(response).to eq(
      "id" => alert.id,
      "walletId" => plan_wallet.id,
      "code" => "low_balance",
      "name" => "Prepaid running low",
      "alertType" => "balance",
      "thresholds" => [
        {"code" => "low", "value" => "5000.0", "recurring" => false, "notifyOn" => %w[triggered resolved]},
        {"code" => "rec", "value" => "500.0", "recurring" => true, "notifyOn" => ["triggered"]}
      ]
    )
    expect(alert.reload.name).to eq("Prepaid running low")
    expect(alert.thresholds.pluck(:value)).to match_array([5_000, 500])
  end

  context "without thresholds" do
    let(:input) { {id: alert.id, name: "Prepaid running low"} }

    it "renames the alert and keeps its thresholds" do
      response = execution["data"]["updatePlanWalletAlert"]

      expect(response["name"]).to eq("Prepaid running low")
      expect(response["thresholds"]).to eq([
        {"code" => "low", "value" => "10000.0", "recurring" => false, "notifyOn" => ["triggered"]}
      ])
    end
  end

  context "with null thresholds" do
    let(:input) { {id: alert.id, thresholds: nil} }

    it "returns value_is_mandatory on thresholds and keeps them" do
      expect_unprocessable_entity(execution, details: {thresholds: ["value_is_mandatory"]})
      expect(alert.reload.thresholds.pluck(:value)).to eq([10_000])
    end
  end

  context "when the alert does not exist" do
    let(:input) { {id: SecureRandom.uuid, name: "Prepaid running low"} }

    it "returns a not found error" do
      expect_not_found(execution, details: {alert: ["not_found"]})
    end
  end

  context "when the alert belongs to another organization" do
    let(:alert) { create(:plan_wallet_alert, name: "Low balance") }

    it "returns a not found error and changes nothing" do
      expect_not_found(execution, details: {alert: ["not_found"]})
      expect(alert.reload.name).to eq("Low balance")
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
