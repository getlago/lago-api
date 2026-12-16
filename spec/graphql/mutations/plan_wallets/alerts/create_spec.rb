# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::Alerts::Create do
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
  let(:plan_wallet_id) { plan_wallet.id }
  let(:thresholds) do
    [
      {code: "rec", value: "500", recurring: true},
      {code: "low", value: "10000", notifyOn: %w[triggered resolved]},
      {code: "critical", value: "2000"}
    ]
  end
  let(:input) do
    {
      planWalletId: plan_wallet_id,
      alertType: "balance",
      code: "low_balance",
      name: "Low balance",
      thresholds:
    }
  end
  let(:mutation) do
    <<~GQL
      mutation($input: CreatePlanWalletAlertInput!) {
        createPlanWalletAlert(input: $input) {
          id walletId code name alertType direction
          thresholds { code value recurring notifyOn }
        }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "creates the alert and returns it, its thresholds by value with the recurring one last" do
    response = execution["data"]["createPlanWalletAlert"]
    created = UsageMonitoring::PlanWalletAlert.where(plan_wallet_id: plan_wallet.id).sole

    expect(created).to have_attributes(organization_id: organization.id, alert_type: "balance", code: "low_balance", name: "Low balance")
    expect(response).to eq(
      "id" => created.id,
      "walletId" => plan_wallet.id,
      "code" => "low_balance",
      "name" => "Low balance",
      "alertType" => "balance",
      "direction" => "decreasing",
      "thresholds" => [
        {"code" => "critical", "value" => "2000.0", "recurring" => false, "notifyOn" => ["triggered"]},
        {"code" => "low", "value" => "10000.0", "recurring" => false, "notifyOn" => %w[triggered resolved]},
        {"code" => "rec", "value" => "500.0", "recurring" => true, "notifyOn" => ["triggered"]}
      ]
    )
  end

  context "when the wallet already has an alert of this type" do
    before { create(:plan_wallet_alert, organization:, plan_wallet:, alert_type: "balance", code: "first_balance") }

    it "returns alert_already_exists on base and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::PlanWalletAlert, :count)

      expect_unprocessable_entity(execution, details: {base: ["alert_already_exists"]})
    end
  end

  context "when the code is taken on the wallet" do
    before { create(:plan_wallet_alert, organization:, plan_wallet:, alert_type: "ongoing_balance", code: "low_balance") }

    it "returns value_already_exist on code and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::PlanWalletAlert, :count)

      expect_unprocessable_entity(execution, details: {code: ["value_already_exist"]})
    end
  end

  context "with more thresholds than the limit" do
    # One more than UsageMonitoring::ThresholdRecord::SOFT_LIMIT (20)
    let(:thresholds) { Array.new(21) { {value: (it * 100).to_s} } }

    it "returns too_many_thresholds on thresholds and creates nothing" do
      expect_unprocessable_entity(execution, details: {thresholds: ["too_many_thresholds"]})
      expect(UsageMonitoring::PlanWalletAlert.where(plan_wallet_id: plan_wallet.id)).to be_empty
    end
  end

  context "with a fraction of a cent" do
    let(:thresholds) { [{value: "1000.5"}] }

    it "returns value_is_invalid on the threshold's value and creates nothing" do
      expect_unprocessable_entity(execution, details: {"thresholds[0].value": ["value_is_invalid"]})
      expect(UsageMonitoring::PlanWalletAlert.where(plan_wallet_id: plan_wallet.id)).to be_empty
    end
  end

  context "when the wallet does not exist" do
    let(:plan_wallet_id) { SecureRandom.uuid }

    it "returns a not found error on the plan wallet" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:plan_wallet_id) { create(:plan_wallet, organization:, catalog_plan:, code: "removed", deleted_at: Time.current).id }

    it "returns a not found error on the plan wallet and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::PlanWalletAlert, :count)

      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:plan_wallet_id) { create(:plan_wallet, organization: other_organization).id }

    it "returns a not found error on the plan wallet and creates nothing" do
      expect { execution }.not_to change(UsageMonitoring::PlanWalletAlert, :count)

      expect_not_found(execution, details: {planWallet: ["not_found"]})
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
