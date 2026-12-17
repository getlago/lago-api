# frozen_string_literal: true

module Invoices
  module CreditPurchaseLock
    private

    # Contract wallet lock order, docs/agents/contract-billing.md: the wallet, the entry, then the invoice row.
    def with_credit_purchase_lock(invoice, wallet_transaction)
      Customers::LockService.call(customer_id: invoice.customer_id, scope: :catalog_wallet) do
        wallet_transaction.catalog_wallet.lock!("FOR NO KEY UPDATE")
        wallet_transaction.lock!("FOR NO KEY UPDATE")
        # The caller's invoice can carry unsaved changes, which lock! refuses.
        invoice.reload(lock: true)

        yield
      end
    end
  end
end
