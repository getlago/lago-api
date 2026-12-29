# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractWallets::AlertResolver do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: alert_id}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid") }
  let_it_be(:alert) do
    create(
      :catalog_wallet_alert,
      organization:,
      catalog_wallet: contract_wallet,
      alert_type: "ongoing_balance",
      code: "low_ongoing",
      name: "Low ongoing"
    )
  end

  let(:required_permission) { "contracts:view" }
  let(:alert_id) { alert.id }
  let(:query) do
    <<~GQL
      query($id: ID!) {
        contractWalletAlert(id: $id) {
          id walletId code name alertType direction
          thresholds { code value recurring notifyOn }
          createdAt updatedAt
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def create_threshold(**attributes)
    create(:catalog_wallet_alert_threshold, organization:, catalog_wallet_alert: alert, **attributes)
  end

  before_all do
    # Created recurring first, so the order of the response comes from the sort, not from insertion.
    create_threshold(code: "rec", value: 100, recurring: true, notify_on: %w[triggered resolved])
    create_threshold(code: "warning", value: 5_000)
    create_threshold(code: "critical", value: 1_000)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  it "returns the alert" do
    expect(execution["data"]["contractWalletAlert"]).to eq(
      "id" => alert.id,
      "walletId" => contract_wallet.id,
      "code" => "low_ongoing",
      "name" => "Low ongoing",
      "alertType" => "ongoing_balance",
      "direction" => "decreasing",
      # One-time thresholds by value, then the recurring one.
      "thresholds" => [
        {"code" => "critical", "value" => "1000.0", "recurring" => false, "notifyOn" => ["triggered"]},
        {"code" => "warning", "value" => "5000.0", "recurring" => false, "notifyOn" => ["triggered"]},
        {"code" => "rec", "value" => "100.0", "recurring" => true, "notifyOn" => %w[triggered resolved]}
      ],
      "createdAt" => alert.created_at.iso8601,
      "updatedAt" => alert.updated_at.iso8601
    )
  end

  context "when the alert does not exist" do
    let(:alert_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {alert: ["not_found"]})
    end
  end

  context "when the alert belongs to another organization" do
    let(:alert_id) { create(:catalog_wallet_alert).id }

    it "returns a not found error" do
      expect_not_found(execution, details: {alert: ["not_found"]})
    end
  end

  context "when the alert is a plan wallet alert" do
    let(:alert_id) { create(:plan_wallet_alert, organization:).id }

    it "returns a not found error" do
      expect_not_found(execution, details: {alert: ["not_found"]})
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
