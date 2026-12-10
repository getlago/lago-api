# frozen_string_literal: true

module Invoices
  class CreateCreditPurchaseService < BaseService
    Result = BaseResult[:invoice, :fee]

    def initialize(wallet_transaction:)
      @wallet_transaction = wallet_transaction
      super
    end

    def call
      return result.forbidden_failure!(code: "wallet_transaction_not_inbound") unless wallet_transaction.inbound?
      return result.forbidden_failure!(code: "wallet_transaction_not_paid") unless wallet_transaction.purchase_amount_cents.positive?

      ActiveRecord::Base.transaction(requires_new: true) do
        # Same lock order as CatalogWallets::Ledger, which settles or fails this entry.
        Customers::LockService.call(customer_id: wallet.customer_id, scope: :catalog_wallet) do
          wallet.lock!("FOR NO KEY UPDATE")
          wallet_transaction.lock!("FOR NO KEY UPDATE")

          if wallet_transaction.invoice_id
            result.invoice = wallet_transaction.invoice
            result.fee = result.invoice.fees.find_by(invoiceable: wallet_transaction)
            next
          end
          next result.forbidden_failure!(code: "wallet_transaction_not_pending") unless wallet_transaction.pending?

          invoice = create_generating_invoice
          fee = Fees::CreateCreditPurchaseService.call!(invoice:, wallet_transaction:).fee
          compute_amounts(invoice, fee)
          Invoices::ApplyInvoiceCustomSectionsService.call!(
            invoice:,
            resources: [Invoices::ApplyInvoiceCustomSectionsService::Resource.from(resource: contract)]
          )
          invoice.tax_status = :pending if %i[provider vies].include?(tax_source(invoice))
          invoice.open!
          wallet_transaction.update!(invoice:)
          CatalogWallets::TransactionWebhooks.enqueue_after_commit("contract_wallet_transaction.created", wallet_transaction)

          # A purchase waiting for VIES is picked up by Customers::ViesCheckJob once the check ends.
          case tax_source(invoice)
          when :lago
            if wallet_transaction.finalizes_before_payment?
              # In a job, which retries a busy numbering lock: taken here, it would fail the top-up.
              Invoices::FinalizeCreditPurchaseJob.perform_after_commit(invoice)
            else
              Invoices::Payments::CreateService.call_async(invoice:)
            end
          when :provider
            Invoices::ProviderTaxes::PullTaxesAndApplyJob.perform_after_commit(invoice:)
          end

          result.invoice = invoice
          result.fee = fee.reload
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :wallet_transaction

    def wallet
      @wallet ||= wallet_transaction.catalog_wallet
    end

    def customer
      @customer ||= wallet.customer
    end

    def contract
      @contract ||= wallet.contract
    end

    def create_generating_invoice
      Invoices::CreateGeneratingService.call!(
        customer:,
        invoice_type: :credit_purchase,
        currency: wallet.currency,
        datetime: Time.current,
        billing_entity: customer.billing_entity,
        purchase_order_number: contract.purchase_order_number,
        connections: contract.connection_snapshot
      ).invoice
    end

    def compute_amounts(invoice, fee)
      if tax_source(invoice) == :lago
        Invoices::ComputeAmountsFromFees.call!(invoice:)
      else
        invoice.fees_amount_cents = fee.amount_cents
        invoice.sub_total_excluding_taxes_amount_cents = fee.amount_cents
      end
    end

    # A tax_on_consumption purchase is never sent to a provider: its total is final at build.
    def tax_source(invoice)
      @tax_source ||= if wallet.tax_on_consumption?
        :lago
      elsif invoice.tax_integration_customer.present?
        :provider
      elsif customer.vies_check_in_progress?
        :vies
      else
        :lago
      end
    end
  end
end
