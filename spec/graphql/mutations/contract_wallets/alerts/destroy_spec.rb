# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::Alerts::Destroy do
  subject(:execution) { destroy_alert }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD") }
  let(:required_permission) { "contracts:update" }
  let(:alert) { create(:catalog_wallet_alert, organization:, catalog_wallet: contract_wallet, code: "low_balance", name: "Low balance") }
  let(:alert_id) { alert.id }
  let(:mutation) do
    <<~GQL
      mutation($input: DestroyContractWalletAlertInput!) {
        destroyContractWalletAlert(input: $input) {
          id walletId code name alertType
          thresholds { code value recurring notifyOn }
        }
      }
    GQL
  end

  def destroy_alert
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input: {id: alert_id}}
    )
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def list_alerts
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: "contracts:view",
      query: "query($id: ID!) { contractWalletAlerts(contractWalletId: $id) { collection { id } } }",
      variables: {id: contract_wallet.id}
    )["data"]["contractWalletAlerts"]["collection"]
  end

  before do
    create(:catalog_wallet_alert_threshold, organization: alert.organization, catalog_wallet_alert: alert, code: "low", value: 10_000)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "deletes the alert for good with its thresholds and returns it" do
    expect(execution["data"]["destroyContractWalletAlert"]).to eq(
      "id" => alert.id,
      "walletId" => contract_wallet.id,
      "code" => "low_balance",
      "name" => "Low balance",
      "alertType" => "balance",
      "thresholds" => []
    )
    expect(UsageMonitoring::CatalogWalletAlert.where(id: alert.id)).to be_empty
    expect(UsageMonitoring::CatalogWalletAlertThreshold.where(catalog_wallet_alert_id: alert.id)).to be_empty
    expect(list_alerts).to be_empty
  end

  context "when the mutation runs a second time" do
    before { destroy_alert }

    it "returns a not found error" do
      expect_not_found(execution, details: {alert: ["not_found"]})
    end
  end

  # The alert was read before the end committed: the service reads the contract again under its lock
  context "when the contract has ended" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "returns contract_not_live and keeps the alert" do
      expect_forbidden_code("contract_not_live")
      expect(UsageMonitoring::CatalogWalletAlert.where(id: alert.id)).to exist
    end
  end

  context "when the wallet has ended" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
    end

    it "returns wallet_alerts_read_only and keeps the alert" do
      expect_forbidden_code("wallet_alerts_read_only")
      expect(UsageMonitoring::CatalogWalletAlert.where(id: alert.id)).to exist
    end
  end

  context "when the alert belongs to another organization" do
    let(:alert) { create(:catalog_wallet_alert) }

    it "returns a not found error and keeps the alert" do
      expect_not_found(execution, details: {alert: ["not_found"]})
      expect(UsageMonitoring::CatalogWalletAlert.where(id: alert.id)).to exist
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
