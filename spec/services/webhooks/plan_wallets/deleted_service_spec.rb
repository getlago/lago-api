# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::PlanWallets::DeletedService do
  subject(:destroy) { PlanWallets::DestroyService.call!(plan_wallet: wallet) }

  include_context "with plan wallet webhooks"

  let(:event_types) { ["plan_wallet.deleted"] }
  let(:wallet) { PlanWallets::CreateService.call!(catalog_plan:, params:).plan_wallet }

  it "delivers the discarded template with its deletion time and settings" do
    expect { destroy }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan_wallet.deleted", wallet, anything)
    expect(wallet).to be_discarded
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(endpoint.webhooks.sole.payload).to eq(plan_wallet_payload("plan_wallet.deleted", wallet))
  end

  it "does not report a repeated deletion" do
    destroy

    expect { PlanWallets::DestroyService.call(plan_wallet: wallet) }.not_to have_enqueued_job(SendWebhookJob)
  end
end
