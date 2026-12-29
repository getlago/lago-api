# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::PlanWalletAlertsQuery do
  subject(:result) { described_class.call(organization:, pagination:, filters:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:) }
  # One alert per type on a wallet: the two alerts cover both types
  let_it_be(:older_alert) do
    create(:plan_wallet_alert, organization:, plan_wallet:, alert_type: "balance", code: "older", created_at: 2.days.ago)
  end
  let_it_be(:newer_alert) do
    create(:plan_wallet_alert, organization:, plan_wallet:, alert_type: "ongoing_balance", code: "newer", created_at: 1.day.ago)
  end

  let(:pagination) { nil }
  let(:filters) { {plan_wallet_id: plan_wallet.id} }

  before_all do
    create(:plan_wallet_alert, organization:, plan_wallet: create(:plan_wallet, organization:))
    create(:plan_wallet_alert)
  end

  it "returns the alerts of the wallet, newest first, with their thresholds loaded" do
    expect(result).to be_success
    expect(result.plan_wallet_alerts).to eq([newer_alert, older_alert])
    expect(result.plan_wallet_alerts.first.association(:thresholds)).to be_loaded
  end

  context "with the same creation time" do
    let_it_be(:other_plan_wallet) { create(:plan_wallet, organization:) }
    let_it_be(:alerts) do
      created_at = 1.hour.ago
      %w[balance ongoing_balance].map do |alert_type|
        create(:plan_wallet_alert, organization:, plan_wallet: other_plan_wallet, alert_type:, code: alert_type, created_at:)
      end
    end

    let(:filters) { {plan_wallet_id: other_plan_wallet.id} }

    it "orders them by id, descending" do
      expect(result.plan_wallet_alerts).to eq(alerts.sort_by(&:id).reverse)
    end
  end

  context "with a wallet of another organization" do
    let(:filters) { {plan_wallet_id: create(:plan_wallet_alert).plan_wallet_id} }

    it "returns no alert" do
      expect(result.plan_wallet_alerts).to be_empty
    end
  end

  context "without a plan wallet id" do
    let(:filters) { {} }

    it "returns no alert" do
      expect(result.plan_wallet_alerts).to be_empty
    end
  end

  context "with pagination" do
    let(:pagination) { {page: 2, limit: 1} }

    it "returns the requested page" do
      expect(result.plan_wallet_alerts).to eq([older_alert])
      expect(result.plan_wallet_alerts.total_count).to eq(2)
    end
  end
end
