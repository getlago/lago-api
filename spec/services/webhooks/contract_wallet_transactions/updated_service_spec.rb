# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::ContractWalletTransactions::UpdatedService do
  subject(:fail_entry) { CatalogWallets::Ledger::FailService.call!(wallet_transaction: entry) }

  include_context "with contract wallet transaction webhooks"

  let(:event_types) { ["contract_wallet_transaction.updated"] }
  let(:invoice) { create(:invoice, :credit_purchase, status: :finalized, organization:, customer:) }
  let(:entry) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:, external_id: "top-up-1",
      credit_amount_cents: 10_000, purchase_amount_cents: 5000, remaining_credit_amount_cents: 0,
      priority: 10, invoice_requires_successful_payment: false)
  end

  it "retains both status changes when a late success arrives before delivery" do
    expect { fail_entry }.to have_enqueued_job_after_commit(SendWebhookJob)
      .with("contract_wallet_transaction.updated", entry, anything)
    failed = top_up_body(entry).merge(
      "status" => "failed", "failed_at" => entry.failed_at.iso8601,
      "lago_invoice_id" => invoice.id, "invoice_requires_successful_payment" => false
    )

    CatalogWallets::Ledger::SettleService.call!(wallet_transaction: entry)
    settled = failed.merge(
      "status" => "settled", "failed_at" => nil, "settled_at" => entry.settled_at.iso8601,
      "updated_at" => entry.updated_at.iso8601, "remaining_credit_amount_cents" => 10_000, "remaining_credit_amount" => "100.00"
    )

    perform_enqueued_jobs(only: SendWebhookJob)

    payloads = endpoint.webhooks.map(&:payload)
    expect(payloads.sort_by { it.dig("contract_wallet_transaction", "status") }).to eq([
      webhook_payload("contract_wallet_transaction.updated", failed),
      webhook_payload("contract_wallet_transaction.updated", settled)
    ])
  end

  it "skips repeated failures, settlements and a stale failure after success" do
    fail_entry
    expect { CatalogWallets::Ledger::FailService.call!(wallet_transaction: entry) }.not_to have_enqueued_job(SendWebhookJob)
    CatalogWallets::Ledger::SettleService.call!(wallet_transaction: entry)
    expect { CatalogWallets::Ledger::SettleService.call!(wallet_transaction: entry) }.not_to have_enqueued_job(SendWebhookJob)
    expect { CatalogWallets::Ledger::FailService.call!(wallet_transaction: entry) }.not_to have_enqueued_job(SendWebhookJob)
  end
end
