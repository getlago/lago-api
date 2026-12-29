# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::PlanWallets::CreatedService do
  subject(:wallet) { PlanWallets::CreateService.call!(catalog_plan:, params:).plan_wallet }

  include_context "with plan wallet webhooks"

  let(:event_types) { ["plan_wallet.created"] }

  it "sends the template as created even if it changes before delivery" do
    expect { wallet }.to have_enqueued_job_after_commit(SendWebhookJob)
      .with("plan_wallet.created", an_instance_of(PlanWallet), anything)
    expected = plan_wallet_payload("plan_wallet.created", wallet)

    PlanWallets::UpdateService.call!(plan_wallet: wallet, params: {name: "Renamed", tax_codes: [], metadata: nil})
    perform_enqueued_jobs(only: SendWebhookJob)

    webhook = endpoint.webhooks.sole
    expect(webhook).to have_attributes(object_id: wallet.id, object_type: "PlanWallet")
    expect(webhook.payload).to eq(expected)
  end

  it "sends nothing if the surrounding transaction rolls back" do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        wallet
        raise ActiveRecord::Rollback
      end
    end.not_to have_enqueued_job(SendWebhookJob)
  end

  it "rejects creation if a concurrent plan deletion commits first", transaction: false do
    plan_id = catalog_plan.id
    creator = ApplicationRecord.transaction do
      CatalogPlans::DestroyService.call!(catalog_plan: CatalogPlan.find(plan_id))
      start_before_commit do
        PlanWallets::CreateService.call(catalog_plan:, params: {code: "credits", currency: "USD"})
      end
    end

    expect(Timeout.timeout(10) { creator.value }.error).to have_attributes(resource: "plan")
    expect(catalog_plan.wallets).to be_empty
    expect(SendWebhookJob).not_to have_been_enqueued.with("plan_wallet.created", anything, anything)
  end

  context "with a credit allocation" do
    let(:params) do
      super().merge(credit_allocations: [{
        code: "top_up", trigger: "ongoing_balance", credit_amount: "50", threshold_credits: "0",
        purchase_amount_cents: 0, invoice_requires_successful_payment: false, priority: 1
      }])
    end

    it "expands only taxes and metadata" do
      perform_enqueued_jobs(only: SendWebhookJob) { wallet }

      expect(wallet.credit_allocations.sole.code).to eq("top_up")
      expect(endpoint.webhooks.sole.payload).to eq(plan_wallet_payload("plan_wallet.created", wallet))
    end
  end

  context "when the endpoint only listens for contract wallets" do
    let(:event_types) { ["contract_wallet.created"] }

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

    it "rechecks #{flag} before delivery" do
      wallet
      organization.disable_feature_flag!(flag)
      perform_enqueued_jobs(only: SendWebhookJob)

      expect(endpoint.webhooks).to be_empty
    end
  end
end
