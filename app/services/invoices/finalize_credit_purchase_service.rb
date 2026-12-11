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
        !invoice.tax_pending? && wallet_transaction.pending? &&
          (invoice.payment_succeeded? || wallet_transaction.settles_at_finalization?)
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

      if invoice.should_sync_invoice?
        Integrations::Aggregator::Invoices::CreateJob.perform_after_commit(invoice:)
      end

      # The payment succeeded while the invoice was still open, so its own sync check refused it.
      if succeeded_payment&.should_sync_payment?
        Integrations::Aggregator::Payments::CreateJob.perform_after_commit(payment: succeeded_payment)
      end

      if invoice.should_sync_hubspot_invoice?
        Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_after_commit(invoice:)
      end

      if provider_taxed?
        Integrations::Aggregator::Taxes::Invoices::CreateJob.perform_after_commit(invoice:)
      end

      if succeeded_payment&.payment_type_provider?
        PaymentProviders::UpdatePaymentReferenceJob.perform_after_commit(succeeded_payment)
      end

      if creates_receipt?
        PaymentReceipts::CreateJob.perform_after_commit(succeeded_payment)
      end

      # Only a purchase that settles at finalization gets here unpaid.
      if !invoice.payment_succeeded?
        Invoices::Payments::CreateService.call_async(invoice:)
      end
    end

    # Provider taxes reference no Lago tax, while Lago and VIES taxes (0% reverse charge included) always do.
    def provider_taxed?
      invoice.customer.tax_customer.present? && invoice.tax_succeeded? &&
        !Fee::AppliedTax.where(fee_id: invoice.fees.select(:id)).where.not(tax_id: nil).exists?
    end

    def succeeded_payment
      @succeeded_payment ||= invoice.payments
        .where(payable_payment_status: :succeeded)
        .order(created_at: :desc)
        .first
    end

    # Only manual and Stripe payments get a receipt, as on other invoices. For Stripe, whichever of
    # this step and the card details job runs second creates it.
    def creates_receipt?
      return false unless succeeded_payment && invoice.organization.issue_receipts_enabled?

      succeeded_payment.payment_type_manual? || stripe_card_details_stored?
    end

    def stripe_card_details_stored?
      succeeded_payment.payment_provider.is_a?(PaymentProviders::StripeProvider) &&
        succeeded_payment.provider_payment_method_data.present?
    end

    def should_deliver_email?
      License.premium? &&
        invoice.billing_entity.email_settings.include?("invoice.finalized")
    end
  end
end
