# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::ContractWalletTransactions::PaymentFailureService do
  subject(:refusal) { Invoices::ResolveCreditPurchasePaymentService.call!(invoice:, payment_status: :failed) }

  include_context "with contract wallet transaction webhooks"

  let(:event_types) { ["contract_wallet_transaction.payment_failure"] }
  let(:invoice_status) { :open }
  let(:invoice) do
    create(:invoice, :credit_purchase, organization:, customer:, status: invoice_status, payment_status: :failed,
      credit_purchase_payment_refused: true)
  end
  let(:entry) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:, external_id: "top-up-1",
      credit_amount_cents: 10_000, purchase_amount_cents: 5000, remaining_credit_amount_cents: 0,
      priority: 10, invoice_requires_successful_payment: invoice_status == :open)
  end
  let(:metadata) { {"order_reference" => "order-1"} }
  let(:failed_body) do
    top_up_body(entry.reload).merge("status" => "failed", "failed_at" => entry.failed_at.iso8601, "metadata" => metadata)
  end

  before { create(:item_metadata, organization:, owner: entry, value: metadata) }

  it "reports the failed entry without its hidden invoice ID even after a late success" do
    expect { refusal }.to have_enqueued_job_after_commit(SendWebhookJob)
      .with("contract_wallet_transaction.payment_failure", entry, anything)
    expected = webhook_payload("contract_wallet_transaction.payment_failure", failed_body)

    invoice.update!(payment_status: :succeeded)
    Invoices::ResolveCreditPurchasePaymentService.call!(invoice:, payment_status: :succeeded)
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(entry.reload).to be_settled
    expect(invoice.reload).to be_visible
    webhook = endpoint.webhooks.sole
    expect(webhook).to have_attributes(object_id: entry.id, object_type: "CatalogWalletTransaction")
    expect(webhook.payload).to eq(expected)
  end

  context "with a finalized invoice" do
    let(:invoice_status) { :finalized }

    it "includes the invoice ID and reports the failure only once" do
      refusal
      expect do
        Invoices::ResolveCreditPurchasePaymentService.call!(invoice:, payment_status: :failed)
      end.not_to have_enqueued_job(SendWebhookJob)
      perform_enqueued_jobs(only: SendWebhookJob)

      body = failed_body.merge("lago_invoice_id" => invoice.id, "invoice_requires_successful_payment" => false)
      expect(endpoint.webhooks.sole.payload).to eq(webhook_payload("contract_wallet_transaction.payment_failure", body))
    end
  end

  it "sends nothing if the transaction rolls back" do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        refusal
        raise ActiveRecord::Rollback
      end
    end.not_to have_enqueued_job(SendWebhookJob)
  end

  context "when the endpoint only subscribes to v1 payment failures" do
    let(:event_types) { ["wallet_transaction.payment_failure"] }

    it "skips both v2 events" do
      expect { refusal }.not_to have_enqueued_job(SendWebhookJob)
    end
  end

  context "when the endpoint only subscribes to transaction updates" do
    let(:event_types) { ["contract_wallet_transaction.updated"] }

    it "skips the payment failure job" do
      expect { refusal }.to have_enqueued_job(SendWebhookJob).with("contract_wallet_transaction.updated", entry, anything)
      expect(SendWebhookJob).to have_been_enqueued.once
    end
  end
end
