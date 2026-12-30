# frozen_string_literal: true

require "rails_helper"

describe Invoices::ResolveCreditPurchasePaymentJob do
  subject(:perform) { described_class.perform_now(invoice, :failed) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
  let(:invoice) do
    create(:invoice, :credit_purchase, organization:, customer:, status: :open, payment_status: :failed)
  end
  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:, purchase_amount_cents: 8_000)
  end

  before { wallet_transaction }

  it_behaves_like "a unique job" do
    let(:job_args) { [invoice, :failed] }
  end

  it "only reports the status change for a queued failure with no recorded refusal" do
    described_class.perform_later(invoice, :failed)
    perform_enqueued_jobs(only: described_class)

    expect(SendWebhookJob).to have_been_enqueued.once.with("contract_wallet_transaction.updated", wallet_transaction, anything)
    expect(SendWebhookJob).not_to have_been_enqueued.with("contract_wallet_transaction.payment_failure", anything, anything)
  end

  it "closes the refused purchase and fails its entry" do
    freeze_time do
      perform

      expect(invoice.reload).to have_attributes(status: "closed", payment_status: "failed")
      expect(wallet_transaction.reload).to have_attributes(status: "failed", failed_at: Time.current)
    end
  end

  context "when the purchase has no entry" do
    let(:wallet_transaction) { nil }

    it "raises the failure" do
      expect { perform }.to raise_error(BaseService::NotFoundFailure)
    end
  end

  describe "retry_on" do
    [
      [BaseLockService::FailedToAcquireLock.new("customer-1-catalog_wallet"), 25],
      [ActiveRecord::StaleObjectError.new("Attempted to update a stale object: Invoice."), 25],
      [ActiveRecord::Deadlocked.new("deadlock detected"), 25],
      [Sequenced::SequenceError.new("Sequenced::SequenceError"), 15]
    ].each do |error, attempts|
      error_class = error.class

      context "when a #{error_class} error is raised" do
        before do
          allow(Invoices::ResolveCreditPurchasePaymentService).to receive(:call!).and_raise(error)
        end

        it "raises a #{error_class.name} error and retries" do
          assert_performed_jobs(attempts, only: [described_class]) do
            expect { described_class.perform_later(invoice, :succeeded) }.to raise_error(error_class)
          end
        end
      end
    end
  end
end
