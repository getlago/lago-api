# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::ReadjustJob do
  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }
  let(:plan_result) { WalletStamps::Readjustments::PlanService::Result.new.tap { it.moves = [] } }

  before do
    allow(Customers::RefreshWalletsService).to receive(:call!).and_return(true)
    allow(WalletStamps::Readjustments::PlanService).to receive(:call!).and_return(plan_result)
  end

  it "runs on the low_priority queue" do
    expect(described_class.new(customer).queue_name).to eq("low_priority")
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [customer] }
  end

  it "refreshes the wallets without arming, then plans" do
    expect(described_class.perform_now(customer)).to eq(plan_result)

    expect(Customers::RefreshWalletsService).to have_received(:call!).with(customer:, arm: false)
    expect(WalletStamps::Readjustments::PlanService).to have_received(:call!).with(customer:)
  end

  context "when the flag is off" do
    let(:organization) { create(:organization) }

    it "does nothing" do
      described_class.perform_now(customer)

      expect(Customers::RefreshWalletsService).not_to have_received(:call!)
      expect(WalletStamps::Readjustments::PlanService).not_to have_received(:call!)
    end
  end
end
