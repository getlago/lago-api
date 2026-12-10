# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::RecomputeJob do
  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }

  it "runs on the low_priority queue" do
    expect(described_class.new(customer).queue_name).to eq("low_priority")
  end

  it "runs the recompute for the customer" do
    create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100)

    expect { described_class.perform_now(customer) }.to change { WalletStamp.where(customer_id: customer.id).pluck(:wallet_code) }.from([]).to(["wallet_a"])
  end

  it "writes the code again after a flag-on although an older row carries it" do
    create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100)
    create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: 1.day.ago.change(usec: 0))

    expect { described_class.perform_now(customer, true) }.to change { WalletStamp.where(customer_id: customer.id).count }.from(1).to(2)
    expect { described_class.perform_now(customer) }.not_to change(WalletStamp, :count)
  end

  it "passes the flip time on, so a re-run of the fan-out adds nothing" do
    create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100)
    create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: 1.day.ago.change(usec: 0), created_at: 1.day.ago)
    flipped_at = Time.current

    described_class.perform_now(customer, true, flipped_at)

    travel_to(3.minutes.from_now) do
      expect { described_class.perform_now(customer, true, flipped_at) }.not_to change(WalletStamp, :count)
    end
  end

  it "writes nothing when the flag is off by the time it runs" do
    create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100)
    Organization.where(id: organization.id).update_all(feature_flags: []) # rubocop:disable Rails/SkipsModelValidations

    expect { described_class.perform_now(customer, true) }.not_to change(WalletStamp, :count)
  end

  it "retries when the customer lock is not acquired" do
    allow(WalletStamps::RecomputeService).to receive(:call!).and_raise(BaseLockService::FailedToAcquireLock)

    expect { described_class.perform_now(customer) }.to have_enqueued_job(described_class).with(customer)
  end
end
