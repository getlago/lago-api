# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::InvoiceLockService do
  let(:lock_service) { described_class.new(invoice:, timeout_seconds:) }
  let(:invoice) { create(:invoice) }
  let(:timeout_seconds) { 5.seconds }

  describe "#call" do
    context "when the lock can be acquired" do
      it "takes an advisory lock named after the invoice" do
        expect(ActiveRecord::Base.advisory_lock_exists?("fonoa-invoice-#{invoice.id}")).to be false

        lock_service.call do
          expect(ActiveRecord::Base.advisory_lock_exists?("fonoa-invoice-#{invoice.id}")).to be true
        end

        expect(ActiveRecord::Base.advisory_lock_exists?("fonoa-invoice-#{invoice.id}")).to be false
      end

      it "exposes the block return value on the result" do
        expect(lock_service.call { :done }.value).to eq(:done)
      end
    end

    context "when the lock cannot be acquired", transaction: false do
      let(:timeout_seconds) { 0.seconds }

      around do |test|
        with_advisory_lock("fonoa-invoice-#{invoice.id}", lock_released_after: 2.seconds) do
          test.run
        end
      end

      it "raises a BaseLockService::FailedToAcquireLock error" do
        expect do
          lock_service.call { nil }
        end.to raise_error(BaseLockService::FailedToAcquireLock, "Failed to acquire lock fonoa-invoice-#{invoice.id}")
      end
    end
  end
end
