# frozen_string_literal: true

module Invoices
  class FinalizeCreditPurchaseService < BaseService
    include Invoices::CreditPurchaseLock

    Result = BaseResult[:invoice]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      result.invoice = invoice

      wallet_transaction = invoice.purchased_catalog_wallet_transaction
      return result.not_found_failure!(resource: "wallet_transaction") unless wallet_transaction

      ActiveRecord::Base.transaction do
        with_credit_purchase_lock(invoice, wallet_transaction) do
          next unless finalizable?(wallet_transaction)

          # The purchase keeps the dates its taxes were computed with: no re-dating at payment.
          Invoices::FinalizeService.call!(invoice:)
          CatalogWallets::Ledger::SettleService.call!(wallet_transaction:)
          enqueue_finalization_effects
        end
      end

      result
    end

    private

    attr_reader :invoice

    def finalizable?(wallet_transaction)
      if invoice.open?
        !invoice.tax_pending? && wallet_transaction.pending? && invoice.payment_succeeded?
      elsif invoice.closed?
        # A late payment after a refusal; a purchase closed by its taxes has no succeeded payment.
        wallet_transaction.failed? && invoice.payment_succeeded?
      else
        false
      end
    end

    def enqueue_finalization_effects
      SendWebhookJob.perform_after_commit("invoice.paid_credit_added", invoice)
      Utils::ActivityLog.produce_after_commit(invoice, "invoice.paid_credit_added")
      Invoices::GenerateDocumentsJob.perform_after_commit(invoice:, notify: should_deliver_email?)

      if invoice.should_sync_hubspot_invoice?
        Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_after_commit(invoice:)
      end
    end

    def should_deliver_email?
      License.premium? &&
        invoice.billing_entity.email_settings.include?("invoice.finalized")
    end
  end
end
