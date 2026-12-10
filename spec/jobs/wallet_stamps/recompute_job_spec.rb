# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::RecomputeJob do
  let(:organization) { create(:organization, feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:) }

  it "runs the recompute for the customer" do
    create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100)

    expect { described_class.perform_now(customer) }.to change { WalletStamp.where(customer_id: customer.id).pluck(:wallet_code) }.from([]).to(["wallet_a"])
  end

  it "writes nothing when the flag is off by the time it runs" do
    create(:wallet, customer:, organization:, code: "wallet_a", ongoing_balance_cents: 100)
    Organization.where(id: organization.id).update_all(feature_flags: []) # rubocop:disable Rails/SkipsModelValidations

    expect { described_class.perform_now(customer) }.not_to change(WalletStamp, :count)
  end

  it "retries when the customer lock is not acquired" do
    allow(WalletStamps::RecomputeService).to receive(:call!).and_raise(BaseLockService::FailedToAcquireLock)

    expect { described_class.perform_now(customer) }.to have_enqueued_job(described_class).with(customer)
  end
end
