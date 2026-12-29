# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::Alerts::Create do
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
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", balance_cents: 1_500) }
  let(:required_permission) { "contracts:update" }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:thresholds) do
    [
      {code: "rec", value: "500", recurring: true},
      {code: "low", value: "2000", notifyOn: %w[triggered resolved]},
      {code: "critical", value: "1000"}
    ]
  end
  let(:input) do
    {
      contractWalletId: contract_wallet_id,
      alertType: "balance",
      code: "low_balance",
      name: "Low balance",
      thresholds:
    }
  end
  let(:mutation) do
    <<~GQL
      mutation($input: CreateContractWalletAlertInput!) {
        createContractWalletAlert(input: $input) {
          id walletId code name alertType direction
          thresholds { code value recurring notifyOn }
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "creates the alert on the active contract and returns it, its thresholds by value with the recurring one last" do
    freeze_time do
      response = execution["data"]["createContractWalletAlert"]
      created = UsageMonitoring::CatalogWalletAlert.where(catalog_wallet_id: contract_wallet.id).sole

      expect(response).to eq(
        "id" => created.id,
        "walletId" => contract_wallet.id,
        "code" => "low_balance",
        "name" => "Low balance",
        "alertType" => "balance",
        "direction" => "decreasing",
        "thresholds" => [
          {"code" => "critical", "value" => "1000.0", "recurring" => false, "notifyOn" => ["triggered"]},
          {"code" => "low", "value" => "2000.0", "recurring" => false, "notifyOn" => %w[triggered resolved]},
          {"code" => "rec", "value" => "500.0", "recurring" => true, "notifyOn" => ["triggered"]}
        ]
      )
      # The service's baseline watches from the balance of 1500 and seeds the opted-in line already past (low, 2000)
      expect(created).to have_attributes(organization_id: organization.id, previous_value: 1_500, last_processed_at: Time.current)
      expect(created.all_triggered_alerts.sole.crossed_thresholds.map { it["code"] }).to eq(["low"])
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when the contract is pending" do
    let(:contract) { create(:contract, :pending, organization:, customer:) }

    it "creates the alert without a previous value" do
      expect(execution["data"]["createContractWalletAlert"]["code"]).to eq("low_balance")
      expect(contract_wallet.alerts.sole).to have_attributes(previous_value: nil, last_processed_at: nil)
    end
  end

  context "when the wallet already has an alert of this type" do
    before { create(:catalog_wallet_alert, organization:, catalog_wallet: contract_wallet, alert_type: "balance", code: "first_balance") }

    it "returns alert_already_exists on base and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::CatalogWalletAlert, :count)

      expect_unprocessable_entity(execution, details: {base: ["alert_already_exists"]})
    end
  end

  context "when the code is taken on the wallet" do
    before { create(:catalog_wallet_alert, organization:, catalog_wallet: contract_wallet, alert_type: "ongoing_balance", code: "low_balance") }

    it "returns value_already_exist on code and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::CatalogWalletAlert, :count)

      expect_unprocessable_entity(execution, details: {code: ["value_already_exist"]})
    end
  end

  context "with a fraction of a cent" do
    let(:thresholds) { [{value: "1000.5"}] }

    it "returns value_is_invalid on the threshold's value and creates nothing" do
      expect_unprocessable_entity(execution, details: {"thresholds[0].value": ["value_is_invalid"]})
      expect(contract_wallet.alerts).to be_empty
    end
  end

  context "when the contract has ended" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "returns contract_not_live and creates nothing" do
      expect_forbidden_code("contract_not_live")
      expect(contract_wallet.alerts).to be_empty
    end
  end

  context "when the wallet has ended" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
    end

    it "returns wallet_alerts_read_only and creates nothing" do
      expect_forbidden_code("wallet_alerts_read_only")
      expect(contract_wallet.alerts).to be_empty
    end
  end

  context "when the wallet does not exist" do
    let(:contract_wallet_id) { SecureRandom.uuid }

    it "returns a not found error on the contract wallet" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:contract_wallet_id) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "removed", deleted_at: Time.current).id
    end

    it "returns a not found error on the contract wallet and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::CatalogWalletAlert, :count)

      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:contract_wallet_id) { create(:catalog_wallet, organization: other_organization).id }

    it "returns a not found error on the contract wallet and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::CatalogWalletAlert, :count)

      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and creates nothing" do
      expect_forbidden_code("feature_unavailable")
      expect(contract_wallet.alerts).to be_empty
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error and creates nothing" do
      expect_forbidden_code("feature_unavailable")
      expect(contract_wallet.alerts).to be_empty
    end
  end
end
