# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class BaseService < ::BaseService
    include CatalogWallets::ContractWalletLock

    REQUEST_FIELDS = {
      credit_amount_cents: :credit_amount,
      threshold_amount_cents: :threshold_credits,
      product: :product_code,
      product_filter: :product_filter_code
    }.freeze

    private

    def lock_wallet(catalog_wallet)
      lock_contract_wallet(catalog_wallet, terminated_code: "wallet_terminated")
    end

    def record_failure!(record)
      result.record_validation_failure!(record:) { REQUEST_FIELDS.fetch(it, it) }
    end
  end
end
