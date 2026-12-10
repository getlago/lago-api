# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::TerminateRelationsJob do
  let(:customer) { create(:customer, :deleted) }

  it "calls the service" do
    allow(Customers::TerminateRelationsService)
      .to receive(:call)
      .with(customer:)
      .and_return(Customers::TerminateRelationsService::Result.new)

    described_class.perform_now(customer_id: customer.id)

    expect(Customers::TerminateRelationsService)
      .to have_received(:call)
  end

  context "when the stamp lock times out while terminating a wallet" do
    let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
    let(:customer) { create(:customer, :deleted, organization:) }
    let!(:wallets) { create_list(:wallet, 3, customer:, organization:, ongoing_balance_cents: 100) }

    before do
      calls = 0
      allow(Wallets::TerminateService).to receive(:call).and_wrap_original do |original, wallet:|
        calls += 1
        raise BaseLockService::FailedToAcquireLock if calls == 2

        original.call(wallet:)
      end
    end

    it "retries and terminates the remaining wallets" do
      perform_enqueued_jobs(only: described_class) do
        described_class.perform_later(customer_id: customer.id)
      end

      expect(wallets.map { it.reload.status }.uniq).to eq(["terminated"])
    end

    it "recomputes the stamp once every wallet is terminated" do
      perform_enqueued_jobs(only: described_class) do
        described_class.perform_later(customer_id: customer.id)
      end

      expect(WalletStamp.where(customer_id: customer.id).order(:effective_from, :created_at).last.wallet_code).to be_nil
    end
  end
end
