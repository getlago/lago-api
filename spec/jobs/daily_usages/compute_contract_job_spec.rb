# frozen_string_literal: true

require "rails_helper"

RSpec.describe DailyUsages::ComputeContractJob do
  subject(:compute_job) { described_class }

  let(:customer) { create(:customer, timezone: "Europe/Paris") }
  let(:contract) { create(:contract, customer:) }
  let(:timestamp) { Time.current }

  describe ".perform" do
    # Jobs enqueued by the previous release carry the same arguments, a contract and a timestamp.
    it "performs a job serialized with the contract and its timestamp" do
      allow(DailyUsages::ComputeContractService).to receive(:call!)
        .and_return(DailyUsages::ComputeContractService::Result.new)
      enqueued_at = Time.zone.parse("2024-01-15 23:20:00 UTC")

      ActiveJob::Base.execute(described_class.new(contract, timestamp: enqueued_at).serialize)

      expect(DailyUsages::ComputeContractService).to have_received(:call!)
        .with(contract:, timestamp: enqueued_at).once
    end

    it "delegates to DailyUsages::ComputeContractService" do
      allow(DailyUsages::ComputeContractService).to receive(:call!)
        .with(contract:, timestamp:)
        .and_return(DailyUsages::ComputeContractService::Result.new)

      compute_job.perform_now(contract, timestamp:)

      expect(DailyUsages::ComputeContractService).to have_received(:call!)
        .with(contract:, timestamp:).once
    end

    it "retries with the same timestamp if the customer lock times out" do
      allow(DailyUsages::ComputeContractService).to receive(:call!)
        .with(contract:, timestamp:)
        .and_raise(BaseLockService::FailedToAcquireLock)

      expect { compute_job.perform_now(contract, timestamp:) }
        .to have_enqueued_job(described_class).with(contract, timestamp:)
    end
  end

  describe "#lock_key_arguments" do
    # 17:20 on Jan 15 in Paris, 01:20 on Jan 16 in Tokyo.
    let(:job) { described_class.new(contract, timestamp: Time.zone.parse("2024-01-15 16:20:00 UTC")) }

    it "returns the contract id and the UTC hour of the timestamp" do
      expect(job.lock_key_arguments).to eq([contract.id, Time.zone.parse("2024-01-15 16:00:00 UTC")])
    end

    it "keeps the same key after the customer timezone changes" do
      key = job.lock_key_arguments
      customer.update!(timezone: "Asia/Tokyo")

      expect(described_class.new(contract.reload, timestamp: Time.zone.parse("2024-01-15 16:20:00 UTC")).lock_key_arguments)
        .to eq(key)
    end

    it "gives each hourly run of the scheduling window its own key" do
      next_run = described_class.new(contract, timestamp: Time.zone.parse("2024-01-15 17:20:00 UTC"))

      expect(next_run.lock_key_arguments).not_to eq(job.lock_key_arguments)
    end
  end
end
