# frozen_string_literal: true

module Invoices
  class ResolveCreditPurchasePaymentService < BaseService
    include Invoices::CreditPurchaseLock

    Result = BaseResult[:invoice]

    def initialize(invoice:, payment_status:)
      @invoice = invoice
      @payment_status = payment_status.to_sym
      super
    end

    def call
      result.invoice = invoice

      case payment_status
      when :succeeded
        Invoices::FinalizeCreditPurchaseService.call!(invoice:)
      when :failed
        wallet_transaction = invoice.purchased_catalog_wallet_transaction
        return result.not_found_failure!(resource: "wallet_transaction") unless wallet_transaction

        fail_refused_purchase(wallet_transaction)
      end

      result
    end

    private

    attr_reader :invoice, :payment_status

    def fail_refused_purchase(wallet_transaction)
      ActiveRecord::Base.transaction do
        with_credit_purchase_lock(invoice, wallet_transaction) do
          next unless refused?(wallet_transaction)

          invoice.closed! if invoice.open?
          CatalogWallets::Ledger::FailService.call!(wallet_transaction:)
        end
      end
    end

    # Read under the lock: a stale refusal that runs after a later success changes nothing, and a
    # refusal of the taxes belongs to CloseCreditPurchaseService.
    def refused?(wallet_transaction)
      (invoice.open? || invoice.finalized?) && invoice.payment_failed? &&
        !invoice.tax_pending? && wallet_transaction.pending?
    end
  end
end
