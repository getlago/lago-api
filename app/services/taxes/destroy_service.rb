# frozen_string_literal: true

module Taxes
  class DestroyService < BaseService
    Result = BaseResult[:tax]

    def initialize(tax:)
      @tax = tax

      super
    end

    def call
      return result.not_found_failure!(resource: "tax") unless tax

      result.tax = tax

      # Wait for wallet tax assignments before finding the affected wallets.
      tax.with_lock("FOR NO KEY UPDATE") do
        return result if tax.discarded?

        # Find affected invoices before removing the tax links.
        draft_invoice_ids

        tax.billing_entities.each do |billing_entity|
          BillingEntities::Taxes::RemoveTaxesService.call!(billing_entity:, tax_codes: [tax.code])
        end

        tax.applied_taxes.delete_all
        tax.draft_fee_taxes.delete_all
        tax.draft_invoice_taxes.delete_all
        tax.credit_notes_taxes.delete_all
        tax.add_ons_taxes.delete_all
        tax.plans_taxes.delete_all
        tax.charges_taxes.delete_all
        tax.commitments_taxes.delete_all
        tax.fixed_charges_taxes.delete_all
        tax.rate_cards_taxes.delete_all
        tax.contracts_taxes.delete_all
        remove_wallet_taxes(PlanWallet, :plan_wallet, "plan_wallet.updated")
        remove_wallet_taxes(CatalogWallet, :catalog_wallet, "contract_wallet.updated")
        # Also remove links on discarded wallets.
        tax.catalog_wallet_applied_taxes.delete_all

        tax.deleted_at = Time.current
        tax.save!
      end

      Invoice.where(id: draft_invoice_ids).update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change

      result
    end

    private

    attr_reader :tax

    def remove_wallet_taxes(wallet_class, association, webhook_type)
      # Lock both the wallet and the link so a concurrent removal cannot report the same edit twice.
      wallet_class.where(organization: tax.organization).joins(:applied_taxes)
        .where(catalog_wallet_applied_taxes: {tax_id: tax.id})
        .lock("FOR NO KEY UPDATE").find_in_batches do |wallets|
          tax.catalog_wallet_applied_taxes.where(association => wallets).delete_all
          now = Time.current
          wallet_class.where(organization: tax.organization, id: wallets).touch_all(time: now) # rubocop:disable Rails/SkipsModelValidations
          wallets.each { it.updated_at = now }
          CatalogWallets::Webhooks.enqueue_after_commit(webhook_type, *wallets)
        end
    end

    def draft_invoice_ids
      @draft_invoice_ids ||= (
        tax.organization.invoices
        .where(customer_id: tax.applicable_customers.select(:id))
        .draft
        .pluck(:id) + tax.draft_fee_taxes.distinct.pluck("fees.invoice_id")
      ).uniq
    end
  end
end
