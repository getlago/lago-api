# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::StopJob do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:flipped_at) { Time.zone.parse("2026-12-05 10:00:00.789") }

  before { create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_a", effective_from: Time.zone.parse("2026-12-05 09:00:00")) }

  it "runs on the low_priority queue" do
    expect(described_class.new(customer).queue_name).to eq("low_priority")
  end

  it "appends the nil row at the flip time given" do
    expect { described_class.perform_now(customer, flipped_at) }.to change { WalletStamp.where(customer_id: customer.id).count }.from(1).to(2)

    expect(WalletStamp.where(customer_id: customer.id).order(:effective_from).last).to have_attributes(wallet_code: nil, effective_from: flipped_at)
  end

  it "accepts a job enqueued without a flip time" do
    expect { described_class.perform_now(customer) }.to change { WalletStamp.where(customer_id: customer.id).count }.from(1).to(2)
  end

  it "retries when the customer lock is not acquired" do
    allow(WalletStamps::StopService).to receive(:call!).and_raise(BaseLockService::FailedToAcquireLock)

    expect { described_class.perform_now(customer, flipped_at) }.to have_enqueued_job(described_class).with(customer, flipped_at)
  end
end
