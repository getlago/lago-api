# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::ContractWalletTransactions::CreatedService do
  subject(:top_up) { ContractWallets::TopUpService.call!(contract_wallet: wallet, params:) }

  include_context "with contract wallet transaction webhooks"

  let(:params) do
    {
      external_id: "top-up-1", credit_amount: "100", purchase_amount_cents: 5000, priority: 10,
      invoice_requires_successful_payment: true, metadata: {"_aj_globalid" => "order-1"}
    }
  end
  let(:event_types) { ["contract_wallet_transaction.created"] }

  it "delivers the pending purchase with its metadata even if the entry has since settled" do
    entry = top_up.wallet_transaction
    pending = top_up_body(entry).merge("metadata" => {"_aj_globalid" => "order-1"})

    CatalogWallets::Ledger::SettleService.call!(wallet_transaction: entry)
    perform_enqueued_jobs(only: SendWebhookJob)

    webhook = endpoint.webhooks.sole
    expect(webhook).to have_attributes(object_id: entry.id, object_type: "CatalogWalletTransaction")
    expect(webhook.payload).to eq(webhook_payload("contract_wallet_transaction.created", pending))
  end

  it "enqueues only the first request after commit" do
    expect { top_up }.to have_enqueued_job_after_commit(SendWebhookJob)
      .with("contract_wallet_transaction.created", an_instance_of(CatalogWalletTransaction), anything)
    expect { ContractWallets::TopUpService.call!(contract_wallet: wallet, params:) }.not_to have_enqueued_job(SendWebhookJob)
  end

  it "sends no additional event when the external id is reused with a different amount" do
    top_up
    conflict = ContractWallets::TopUpService.call(contract_wallet: wallet, params: params.merge(credit_amount: "200"))

    expect(conflict.error.messages).to eq({external_id: ["value_already_exists"]})
    expect(SendWebhookJob).to have_been_enqueued.once
  end

  it "discards the event if the outer transaction rolls back" do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        top_up
        raise ActiveRecord::Rollback
      end
    end.not_to have_enqueued_job(SendWebhookJob)
  end

  context "with a free top-up and an endpoint subscribed to all events" do
    let(:params) { {external_id: "top-up-1", credit_amount: "100", priority: 10} }
    let(:event_types) { nil }

    it "reports a settled entry and a single wallet balance change" do
      perform_enqueued_jobs(only: SendWebhookJob) { top_up }

      entry = top_up.wallet_transaction
      settled = top_up_body(entry).merge(
        "status" => "settled", "settled_at" => entry.settled_at.iso8601,
        "purchase_amount_cents" => 0, "invoice_requires_successful_payment" => nil,
        "remaining_credit_amount_cents" => 10_000, "remaining_credit_amount" => "100.00"
      )
      expect(endpoint.webhooks.pluck(:webhook_type)).to match_array(%w[contract_wallet_transaction.created contract_wallet.updated])
      created = endpoint.webhooks.find_by!(webhook_type: "contract_wallet_transaction.created")
      expect(created.payload).to eq(webhook_payload("contract_wallet_transaction.created", settled))
      updated = endpoint.webhooks.find_by!(webhook_type: "contract_wallet.updated")
      expect(updated.payload.dig("contract_wallet", "balance_cents")).to eq(10_000)
    end
  end

  [[], ["wallet_transaction.created"], ["contract_wallet_transaction.updated"]].each do |events|
    context "when the endpoint subscribes to #{events.inspect}" do
      let(:event_types) { events }

      it "skips the creation job" do
        expect { top_up }.not_to have_enqueued_job(SendWebhookJob)
      end
    end
  end

  %w[product_catalog catalog_wallets].each do |flag|
    context "without #{flag}" do
      let(:feature_flags) { super() - [flag] }

      it "does not enqueue the event" do
        expect { top_up }.not_to have_enqueued_job(SendWebhookJob)
      end
    end

    it "rechecks #{flag} when delivering the event" do
      top_up
      organization.disable_feature_flag!(flag)
      perform_enqueued_jobs(only: SendWebhookJob)

      expect(endpoint.webhooks).to be_empty
    end
  end
end
