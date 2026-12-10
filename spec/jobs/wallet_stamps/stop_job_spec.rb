# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::StopJob do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }

  it "runs the stop for the customer" do
    create(:wallet_stamp, customer:, wallet_code: "wallet_a", effective_from: 1.hour.ago.change(usec: 0))

    expect { described_class.perform_now(customer) }.to change { WalletStamp.where(customer_id: customer.id).count }.from(1).to(2)
  end

  it "retries when the customer lock is not acquired" do
    allow(WalletStamps::StopService).to receive(:call!).and_raise(BaseLockService::FailedToAcquireLock)

    expect { described_class.perform_now(customer) }.to have_enqueued_job(described_class).with(customer)
  end
end
