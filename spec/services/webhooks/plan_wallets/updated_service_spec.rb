# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::PlanWallets::UpdatedService do
  subject(:update) { PlanWallets::UpdateService.call!(plan_wallet: wallet, params: settings) }

  include_context "with plan wallet webhooks"

  let(:event_types) { ["plan_wallet.updated"] }
  let(:wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "credits") }

  it "sends a single complete template for a combined edit" do
    expect { update }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan_wallet.updated", wallet, anything)
    expected = plan_wallet_payload("plan_wallet.updated", wallet)
    PlanWallets::DestroyService.call!(plan_wallet: wallet)
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(endpoint.webhooks.sole.payload).to eq(expected)
  end

  %i[name scope metadata tax_codes].each do |field|
    context "when only #{field} changes" do
      let(:settings) { super().slice(field) }

      it "reports the edit and skips a repeated request" do
        expect { update }.to have_enqueued_job(SendWebhookJob).with("plan_wallet.updated", wallet, anything).once

        travel 1.minute do
          expect do
            PlanWallets::UpdateService.call!(plan_wallet: wallet, params: settings)
          end.not_to have_enqueued_job(SendWebhookJob)
        end
      end
    end
  end

  context "when a contract already copied the template" do
    let(:event_types) { %w[plan_wallet.updated contract_wallet.updated] }
    let(:contract) { create(:contract, :pending, organization:, catalog_plan:) }
    let(:copy) { Contracts::MaterializeWalletsService.call!(contract:).wallets.sole }

    before { wallet }

    it "only reports the template and leaves the copy unchanged" do
      expect { update }.not_to change { copy.reload.attributes }
      perform_enqueued_jobs(only: SendWebhookJob)

      expect(endpoint.webhooks.sole.webhook_type).to eq("plan_wallet.updated")
    end
  end

  it "sends nothing when a related edit fails" do
    result = PlanWallets::UpdateService.call(plan_wallet: wallet, params: settings.merge(tax_codes: ["unknown"]))

    expect(result).not_to be_success
    expect(SendWebhookJob).not_to have_been_enqueued
  end
end
