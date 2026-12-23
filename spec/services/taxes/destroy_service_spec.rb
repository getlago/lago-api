# frozen_string_literal: true

require "rails_helper"

RSpec.describe Taxes::DestroyService do
  subject(:destroy_service) { described_class.new(tax:) }

  let(:billing_entity) { organization.default_billing_entity }
  let(:tax) { create(:tax, :applied_to_billing_entity, organization:) }
  let(:customer) { create(:customer, organization:) }

  describe "#call" do
    let_it_be(:organization) { create(:organization) }

    before { tax }

    it "destroys the tax" do
      expect { destroy_service.call }.to change(Tax, :count).by(-1)
    end

    it "marks invoices as ready to be refreshed" do
      draft_invoice = create(:invoice, :draft, organization:, customer:)

      expect { destroy_service.call }.to change { draft_invoice.reload.ready_to_be_refreshed }.to(true)
        .and not_change(draft_invoice, :updated_at)
    end

    context "when the tax is applied to plan and contract wallets" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:tax) { create(:tax, organization:) }
      let(:other_tax) { create(:tax, organization:) }
      let(:wallets) { create_list(:catalog_wallet, 2, organization:) }
      let(:discarded) { create(:catalog_wallet, organization:, deleted_at: 1.day.ago) }
      let(:templates) { create_list(:plan_wallet, 2, organization:) }
      let(:discarded_template) { create(:plan_wallet, organization:, deleted_at: 1.day.ago) }

      before do
        [*wallets, discarded].each { create(:catalog_wallet_applied_tax, organization:, tax:, catalog_wallet: it) }
        [*templates, discarded_template].each { create(:catalog_wallet_applied_tax, :plan_level, organization:, tax:, plan_wallet: it) }
        create(:catalog_wallet_applied_tax, organization:, tax: other_tax, catalog_wallet: wallets.first)
        create(:catalog_wallet_applied_tax, :plan_level, organization:, tax: other_tax, plan_wallet: templates.first)
      end

      it "dates only kept wallets even without subscribers" do
        organization.webhook_endpoints.sole.update!(event_types: [])

        travel 2.seconds do
          expect { destroy_service.call }.to change { wallets.first.reload.updated_at }
            .and change { templates.first.reload.updated_at }
            .and not_change { discarded.reload.updated_at }
            .and not_change { discarded_template.reload.updated_at }
            .and not_have_enqueued_job(SendWebhookJob)
        end
      end

      it "enqueues one batch per wallet type after commit" do
        batches = []
        watcher = ->(event) { batches << event.payload[:jobs].map { it.arguments.first } }

        ActiveSupport::Notifications.subscribed(watcher, "enqueue_all.active_job") do
          ApplicationRecord.transaction do
            destroy_service.call
            expect(batches).to be_empty
          end
        end

        expect(batches).to contain_exactly(
          %w[plan_wallet.updated plan_wallet.updated],
          %w[contract_wallet.updated contract_wallet.updated]
        )
      end

      it "reports the remaining taxes once per kept wallet" do
        travel 2.seconds
        expect { destroy_service.call }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_wallet.updated", anything, anything).twice
        expect(SendWebhookJob).to have_been_enqueued.with("plan_wallet.updated", anything, anything).twice
        expect { described_class.call!(tax:) }.not_to have_enqueued_job(SendWebhookJob)
        perform_enqueued_jobs(only: SendWebhookJob)

        expect(CatalogWalletAppliedTax.where(organization:, tax_id: tax.id)).to be_empty
        expect(wallets.first.reload.taxes).to contain_exactly(other_tax)
        expect(templates.first.reload.taxes).to contain_exactly(other_tax)

        updates = organization.webhooks.map do |hook|
          precision = (hook.webhook_type == "contract_wallet.updated") ? 6 : 0
          expect(hook.payload.dig(hook.payload.fetch("object_type"), "updated_at")).to eq(Time.current.iso8601(precision))
          [hook.webhook_type, hook.object_id, hook.payload.dig(hook.payload.fetch("object_type"), "taxes").pluck("code")]
        end
        expect(updates).to contain_exactly(
          ["contract_wallet.updated", wallets.first.id, [other_tax.code]],
          ["contract_wallet.updated", wallets.last.id, []],
          ["plan_wallet.updated", templates.first.id, [other_tax.code]],
          ["plan_wallet.updated", templates.last.id, []]
        )
      end

      context "when only plan wallet updates have subscribers" do
        before { organization.webhook_endpoints.sole.update!(event_types: ["plan_wallet.updated"]) }

        it "removes all links and queues only template updates" do
          expect { destroy_service.call }.to have_enqueued_job(SendWebhookJob).with("plan_wallet.updated", anything, anything).twice
          expect(SendWebhookJob).not_to have_been_enqueued.with("contract_wallet.updated", anything, anything)
          expect(tax.catalog_wallet_applied_taxes).to be_empty
        end
      end

      it "sends nothing if the deletion rolls back" do
        ApplicationRecord.transaction(requires_new: true) do
          destroy_service.call
          raise ActiveRecord::Rollback
        end

        expect(SendWebhookJob).not_to have_been_enqueued
        expect(wallets.last.taxes).to contain_exactly(tax)
        expect(templates.last.taxes).to contain_exactly(tax)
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

  context "when wallet changes overlap tax deletion", transaction: false do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:tax) { create(:tax, organization:) }
    let(:template) { create(:plan_wallet, organization:) }
    let(:wallet) { create(:catalog_wallet, organization:) }
    let(:params) { {tax_codes: [tax.code]} }

    before do
      template
      wallet
      tax
    end

    it "waits for the tax before locking a template" do
      edit = tax.with_lock("FOR NO KEY UPDATE") do
        start_before_commit { PlanWallets::UpdateService.call!(plan_wallet: template, params:) }.tap do
          expect(PlanWallet.where(id: template.id).lock("FOR UPDATE NOWAIT").pluck(:id)).to eq([template.id])
        end
      end

      expect(Timeout.timeout(10) { edit.value }).to be_success
    end

    it "waits for the tax before locking a contract wallet" do
      edit = tax.with_lock("FOR NO KEY UPDATE") do
        start_before_commit { ContractWallets::UpdateService.call!(contract_wallet: wallet, params:) }.tap do
          expect(CatalogWallet.where(id: wallet.id).lock("FOR UPDATE NOWAIT").pluck(:id)).to eq([wallet.id])
        end
      end

      expect(Timeout.timeout(10) { edit.value }).to be_success
    end

    context "when the plan is deleted" do
      let(:plan) { create(:catalog_plan, organization:) }
      let(:ids) { Array.new(2) { SecureRandom.uuid }.sort }
      let(:template) { create(:plan_wallet, organization:, catalog_plan: plan, id: ids.last) }
      let(:lower_template) { create(:plan_wallet, organization:, catalog_plan: plan, id: ids.first) }

      before do
        [template, lower_template].each do |plan_wallet|
          create(:catalog_wallet_applied_tax, :plan_level, plan_wallet:, organization:, tax:)
        end
      end

      it "waits for the lower ID before locking the template created first" do
        deletion = lower_template.with_lock do
          start_before_commit { CatalogPlans::DestroyService.call!(catalog_plan: plan) }.tap do
            template.lock!("FOR UPDATE NOWAIT")
            destroy_service.call!
          end
        end

        expect(Timeout.timeout(10) { deletion.value }).to be_success
        expect(plan.reload).to be_discarded
        expect(tax.reload).to be_discarded
      end
    end

    context "when a pending contract changes plans" do
      let(:contract) { create(:contract, :pending, organization:, catalog_plan: create(:catalog_plan, organization:)) }
      let(:wallet) { create(:catalog_wallet, organization:, contract:, customer: contract.customer) }
      let(:params) { {plan_code: template.catalog_plan.code} }

      before do
        create(:catalog_wallet_applied_tax, :plan_level, plan_wallet: template, organization:, tax:)
        create(:catalog_wallet_applied_tax, catalog_wallet: wallet, organization:, tax:)
      end

      it "waits for the replacement template before discarding the old wallet" do
        edit = template.with_lock do
          start_before_commit { Contracts::UpdateService.call!(contract:, params:) }.tap do
            wallet.lock!("FOR UPDATE NOWAIT")
            destroy_service.call!
          end
        end

        expect(Timeout.timeout(10) { edit.value }).to be_success
        expect(wallet.reload).to be_discarded
        expect(contract.wallets.reload.sole.applied_taxes).to be_empty
      end
    end

    it "reports removal from both wallets when the assignments commit first" do
      deletion = ApplicationRecord.transaction do
        PlanWallets::UpdateService.call!(plan_wallet: template, params:)
        ContractWallets::UpdateService.call!(contract_wallet: wallet, params:)
        start_before_commit { described_class.call!(tax:) }
      end

      expect(Timeout.timeout(10) { deletion.value }).to be_success
      perform_enqueued_jobs(only: SendWebhookJob)

      [template, wallet].each do |record|
        expect(record.reload.applied_taxes).to be_empty
        snapshots = organization.webhooks.where(object_id: record.id).map do |hook|
          hook.payload.dig(hook.payload.fetch("object_type"), "taxes").pluck("code")
        end
        expect(snapshots).to contain_exactly([tax.code], [])
      end
    end

    it "rejects an assignment when the deletion commits first" do
      edit = ApplicationRecord.transaction do
        destroy_service.call!
        start_before_commit { PlanWallets::UpdateService.call(plan_wallet: template, params:) }
      end

      expect(Timeout.timeout(10) { edit.value }.error).to have_attributes(resource: "tax")
      expect(template.reload.applied_taxes).to be_empty
      expect(SendWebhookJob).not_to have_been_enqueued
    end

    context "when a contract copies a template with the tax" do
      let(:contract) { create(:contract, :pending, organization:, catalog_plan: template.catalog_plan) }

      before do
        organization.webhook_endpoints.sole.update!(event_types: ["contract_wallet.updated"])
        create(:catalog_wallet_applied_tax, :plan_level, plan_wallet: template, organization:, tax:)
        contract
      end

      it "includes the new copy even without subscribers to template updates" do
        deletion = ApplicationRecord.transaction do
          Contracts::MaterializeWalletsService.call!(contract:)
          start_before_commit { described_class.call!(tax:) }
        end

        expect(Timeout.timeout(10) { deletion.value }).to be_success
        perform_enqueued_jobs(only: SendWebhookJob)

        expect(contract.wallets.sole.applied_taxes).to be_empty
        expect(organization.webhooks.sole.payload.dig("contract_wallet", "taxes")).to eq([])
      end
    end
  end
end
