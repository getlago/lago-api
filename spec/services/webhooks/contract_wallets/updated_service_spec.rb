# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::ContractWallets::UpdatedService do
  subject(:update) { ContractWallets::UpdateService.call!(contract_wallet: wallet, params: settings) }

  include_context "with contract wallet webhooks"

  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "credits") }
  let(:event_types) { ["contract_wallet.updated"] }

  it "sends the complete wallet once for a combined edit" do
    expect { update }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract_wallet.updated", wallet, anything)
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(endpoint.webhooks.sole.payload).to eq(wallet_payload("contract_wallet.updated", wallet))
  end

  it "distinguishes balance changes within the same second" do
    first = Time.utc(2026, 4, 15, 10, 0, 0, 123_456)
    second = first.change(usec: 123_457)

    [first, second].each_with_index do |time, index|
      travel_to(time, with_usec: true) do
        ContractWallets::TopUpService.call!(contract_wallet: wallet, params: {external_id: "free-#{index}", credit_amount: "10"})
      end
    end
    perform_enqueued_jobs(only: SendWebhookJob)

    updates = endpoint.webhooks.map { it.payload.fetch("contract_wallet").values_at("balance_cents", "updated_at") }
    expect(updates).to contain_exactly([1000, first.iso8601(6)], [2000, second.iso8601(6)])
  end

  {name: nil, scope: [], metadata: nil, tax_codes: []}.each do |field, cleared_value|
    context "when only #{field} changes" do
      let(:settings) { super().slice(field) }

      it "reports the change once and skips a repeated request" do
        expect { update }.to have_enqueued_job(SendWebhookJob).with("contract_wallet.updated", wallet, anything).once

        travel 1.minute do
          expect do
            ContractWallets::UpdateService.call!(contract_wallet: wallet, params: settings)
          end.not_to have_enqueued_job(SendWebhookJob)
        end
      end

      it "reports clearing the setting" do
        update

        expect do
          ContractWallets::UpdateService.call!(contract_wallet: wallet, params: {field => cleared_value})
        end.to have_enqueued_job(SendWebhookJob).with("contract_wallet.updated", wallet, anything).once
      end
    end
  end

  it "skips repeated settings even when a tax code is supplied twice" do
    update

    expect do
      ContractWallets::UpdateService.call!(contract_wallet: wallet, params: settings.merge(tax_codes: [tax.code, tax.code]))
    end.not_to have_enqueued_job(SendWebhookJob)
  end

  it "skips an invalid edit" do
    result = ContractWallets::UpdateService.call(contract_wallet: wallet, params: settings.merge(tax_codes: ["unknown"]))

    expect(result).not_to be_success
    expect(SendWebhookJob).not_to have_been_enqueued
  end

  it "skips a pending purchase and a failed payment, then reports a late settlement once" do
    params = {external_id: "purchase-1", credit_amount: "100", purchase_amount_cents: 5000, invoice_requires_successful_payment: true}
    entry = ContractWallets::TopUpService.call!(contract_wallet: wallet, params:).wallet_transaction
    CatalogWallets::Ledger::FailService.call!(wallet_transaction: entry)
    expect(SendWebhookJob).not_to have_been_enqueued

    2.times { CatalogWallets::Ledger::SettleService.call!(wallet_transaction: entry) }
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(endpoint.webhooks.sole.payload.dig("contract_wallet", "balance_cents")).to eq(10_000)
  end

  it "reports the settled balance alongside the last ongoing balance refresh" do
    synced_at = 1.hour.ago.change(usec: 0)
    wallet.update!(ongoing_balance_cents: -300, last_ongoing_balance_sync_at: synced_at)

    ContractWallets::TopUpService.call!(contract_wallet: wallet, params: {external_id: "free-1", credit_amount: "10"})
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(endpoint.webhooks.sole.payload.fetch("contract_wallet")).to include(
      "balance_cents" => 1000, "ongoing_balance_cents" => -300, "last_ongoing_balance_sync_at" => synced_at.iso8601(6)
    )
  end

  it "discards the event if the outer transaction rolls back" do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        update
        raise ActiveRecord::Rollback
      end
    end.not_to have_enqueued_job(SendWebhookJob)
  end
end
