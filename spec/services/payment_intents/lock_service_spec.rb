# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentIntents::LockService do
  let(:lock_service) { described_class.new(invoice:, timeout_seconds:) }
  let(:invoice) { create(:invoice) }
  let(:timeout_seconds) { 5.seconds }
  let(:lock_key) { "payment-intents-invoice-#{invoice.id}" }

  describe "#call" do
    it "holds an advisory lock while the block runs" do
      expect(ActiveRecord::Base.advisory_lock_exists?(lock_key)).to be false

      lock_service.call do
        expect(ActiveRecord::Base.advisory_lock_exists?(lock_key)).to be true
      end

      expect(ActiveRecord::Base.advisory_lock_exists?(lock_key)).to be false
    end

    context "when another request holds the lock", transaction: false do
      let(:timeout_seconds) { 0.seconds }

      around do |test|
        with_advisory_lock(lock_key, lock_released_after: 2.seconds) do
          test.run
        end
      end

      it "raises a BaseLockService::FailedToAcquireLock error" do
        expect { lock_service.call { nil } }.to raise_error(BaseLockService::FailedToAcquireLock, "Failed to acquire lock #{lock_key}")
      end
    end
  end
end
