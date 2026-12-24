# frozen_string_literal: true

require "rails_helper"

RSpec.describe Taxes::DestroyService do
  subject(:destroy_service) { described_class.new(tax:) }

  let_it_be(:organization) { create(:organization) }
  let(:billing_entity) { organization.default_billing_entity }
  let(:tax) { create(:tax, :applied_to_billing_entity, organization:) }
  let(:customer) { create(:customer, organization:) }

  describe "#call" do
    before { tax }

    it "destroys the tax" do
      expect { destroy_service.call }.to change(Tax, :count).by(-1)
    end

    it "marks invoices as ready to be refreshed" do
      draft_invoice = create(:invoice, :draft, organization:, customer:)

      expect { destroy_service.call }.to change { draft_invoice.reload.ready_to_be_refreshed }.to(true)
        .and not_change(draft_invoice, :updated_at)
    end

    context "when the tax is applied to contract wallets" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:tax) { create(:tax, organization:) }
      let(:other_tax) { create(:tax, organization:) }
      let(:wallets) { create_list(:catalog_wallet, 2, organization:) }
      let(:discarded) { create(:catalog_wallet, organization:, deleted_at: 1.day.ago) }

      before do
        [*wallets, discarded].each { create(:catalog_wallet_applied_tax, organization:, tax:, catalog_wallet: it) }
        create(:catalog_wallet_applied_tax, :plan_level, organization:, tax:)
        create(:catalog_wallet_applied_tax, organization:, tax: other_tax, catalog_wallet: wallets.first)
      end

      it "dates only kept wallets even without subscribers" do
        organization.webhook_endpoints.sole.update!(event_types: [])

        travel 2.seconds do
          expect { destroy_service.call }.to change { wallets.first.reload.updated_at }
            .and not_change { discarded.reload.updated_at }
            .and not_have_enqueued_job(SendWebhookJob)
        end
      end

      it "enqueues the wallet updates in one batch after commit" do
        batches = []
        watcher = ->(event) { batches << event.payload[:jobs].map { it.arguments.first } }

        ActiveSupport::Notifications.subscribed(watcher, "enqueue_all.active_job") do
          ApplicationRecord.transaction do
            destroy_service.call
            expect(batches).to be_empty
          end
        end

        expect(batches).to eq([%w[contract_wallet.updated contract_wallet.updated]])
      end

      it "reports the remaining taxes once per kept contract wallet" do
        travel 2.seconds
        expect { destroy_service.call }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_wallet.updated", anything, anything).twice
        expect { described_class.call!(tax:) }.not_to have_enqueued_job(SendWebhookJob)
        perform_enqueued_jobs(only: SendWebhookJob)

        expect(CatalogWalletAppliedTax.where(organization:, tax_id: tax.id)).to be_empty
        expect(wallets.first.reload.taxes).to contain_exactly(other_tax)
        expect(organization.webhooks.map { it.payload.dig("contract_wallet", "updated_at") }).to all(eq(Time.current.iso8601(6)))
        expect(organization.webhooks.map { |hook| [hook.object_id, hook.payload.dig("contract_wallet", "taxes").pluck("code")] })
          .to match_array([[wallets.first.id, [other_tax.code]], [wallets.last.id, []]])
      end

      it "sends nothing if the deletion rolls back" do
        ApplicationRecord.transaction(requires_new: true) do
          destroy_service.call
          raise ActiveRecord::Rollback
        end

        expect(SendWebhookJob).not_to have_been_enqueued
        expect(wallets.last.taxes).to contain_exactly(tax)
      end
    end

    context "when the tax is applied only to a Rate Card" do
      let(:tax) { create(:tax, organization:) }
      let(:rate_card) { create(:rate_card, organization:) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
      let(:draft_invoice) { create(:invoice, :draft, organization:, customer:) }

      before do
        create(:rate_card_applied_tax, rate_card:, tax:, organization:)
        fee = create(:product_fee, invoice: draft_invoice, rate_card_rate:)
        create(:fee_applied_tax, fee:, tax:)
      end

      it "marks the draft invoice as ready to be refreshed" do
        expect { destroy_service.call }.to change { draft_invoice.reload.ready_to_be_refreshed }.to(true)
          .and not_change(draft_invoice, :updated_at)
      end
    end

    it "does not remove the other tax from the default billing entity" do
      expect { destroy_service.call }.to change { billing_entity.applied_taxes.count }.by(-1)
    end

    it "hard-deletes applicable join records and keeps non-draft invoice/fee taxes" do
      # Associations that must be removed on discard
      customer = create(:customer, organization:)
      customer_tax = create(:customer_applied_tax, customer:, tax:)

      # billing_entity = tax.organization.default_billing_entity
      billing_entity_tax = tax.billing_entities_taxes.sole
      billing_entity2 = create(:billing_entity, organization:)
      billing_entity_tax2 = create(:billing_entity_applied_tax, billing_entity: billing_entity2, tax:)
      billing_entity3 = create(:billing_entity, organization:)
      billing_entity_tax3 = create(:billing_entity_applied_tax, billing_entity: billing_entity3, tax: create(:tax))

      add_on = create(:add_on, organization:)
      add_on_tax = create(:add_on_applied_tax, add_on:, tax:)

      plan = create(:plan, organization:)
      plan_tax = create(:plan_applied_tax, plan:, tax:)

      charge = create(:standard_charge, organization:)
      charge_tax = create(:charge_applied_tax, charge:, tax:)

      commitment = create(:commitment, organization:)
      commitment_tax = create(:commitment_applied_tax, commitment:, tax:)

      fixed_charge = create(:fixed_charge, organization:)
      fixed_charge_tax = create(:fixed_charge_applied_tax, fixed_charge:, tax:)

      rate_card = create(:rate_card, organization:)
      rate_card_tax = create(:rate_card_applied_tax, rate_card:, tax:, organization:)

      contract_tax = create(:contract_applied_tax, contract: create(:contract, organization:), tax:)

      plan_wallet_tax = create(:catalog_wallet_applied_tax, :plan_level, tax:, organization:)
      catalog_wallet_tax = create(:catalog_wallet_applied_tax, tax:, organization:)

      credit_note = create(:credit_note, organization:)
      credit_note_tax = create(:credit_note_applied_tax, credit_note:, tax:)

      # Invoices and fees: draft should be removed, finalized should remain
      finalized_invoice = create(:invoice, status: :finalized)
      finalized_invoice_tax = create(:invoice_applied_tax, invoice: finalized_invoice, tax:)
      finalized_fee = create(:fee, invoice: finalized_invoice)
      finalized_fee_tax = create(:fee_applied_tax, fee: finalized_fee, tax:)

      draft_invoice = create(:invoice, status: :draft)
      draft_invoice_tax = create(:invoice_applied_tax, invoice: draft_invoice, tax:)
      draft_fee = create(:fee, invoice: draft_invoice)
      draft_fee_tax = create(:fee_applied_tax, fee: draft_fee, tax:)

      expect { destroy_service.call }.to change { tax.reload.discarded? }.from(false).to(true)

      # join tables removed
      expect { customer_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { billing_entity_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { billing_entity_tax2.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { add_on_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { plan_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { charge_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { commitment_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { fixed_charge_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { rate_card_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { contract_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { plan_wallet_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { catalog_wallet_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { credit_note_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)

      # Draft invoice/fee taxes removed
      expect { draft_invoice_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
      expect { draft_fee_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)

      # Finalized invoice/fee taxes kept
      expect(finalized_invoice.reload.applied_taxes).to include(finalized_invoice_tax)
      expect(finalized_fee.reload.applied_taxes).to include(finalized_fee_tax)

      # We ensure that we don't call the BillingEntities::RemoveTaxesService on all BillingEntities
      expect(billing_entity_tax3.reload).to be_persisted
    end

    context "when tax is not found" do
      let(:tax) { nil }

      it "returns an error" do
        result = destroy_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("tax_not_found")
      end
    end
  end
end
