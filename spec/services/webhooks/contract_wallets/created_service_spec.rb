# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::ContractWallets::CreatedService do
  subject(:wallet) { ContractWallets::CreateService.call!(contract:, params:).contract_wallet }

  include_context "with contract wallet webhooks"

  let(:params) { settings.merge(code: "credits", currency: "USD") }
  let(:event_types) { ["contract_wallet.created"] }

  it "sends the wallet as created even if its settings changed before delivery" do
    expect { wallet }.to have_enqueued_job_after_commit(SendWebhookJob)
      .with("contract_wallet.created", an_instance_of(CatalogWallet), anything)
    expected = wallet_payload("contract_wallet.created", wallet)

    ContractWallets::UpdateService.call!(contract_wallet: wallet, params: {name: "Renamed", tax_codes: [], metadata: nil})
    perform_enqueued_jobs(only: SendWebhookJob)

    webhook = endpoint.webhooks.sole
    expect(webhook).to have_attributes(object_id: wallet.id, object_type: "CatalogWallet")
    expect(webhook.payload).to eq(expected)
  end

  it "delivers the creation event even if the wallet has since been deleted" do
    expected = wallet_payload("contract_wallet.created", wallet)

    ContractWallets::DestroyService.call!(contract_wallet: wallet)
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(endpoint.webhooks.sole.payload).to eq(expected)
  end

  context "when the endpoint only subscribes to wallet updates" do
    let(:event_types) { ["contract_wallet.updated"] }

    it "skips the creation job" do
      expect { wallet }.not_to have_enqueued_job(SendWebhookJob)
    end
  end

  %w[product_catalog catalog_wallets].each do |flag|
    context "without #{flag}" do
      let(:feature_flags) { super() - [flag] }

      it "does not enqueue the event" do
        expect { wallet }.not_to have_enqueued_job(SendWebhookJob)
      end
    end

    it "rechecks #{flag} when delivering the event" do
      wallet
      organization.disable_feature_flag!(flag)
      perform_enqueued_jobs(only: SendWebhookJob)

      expect(endpoint.webhooks).to be_empty
    end
  end
end
