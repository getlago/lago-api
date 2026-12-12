# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class BaseService < ::BaseService
    include CatalogWallets::WalletLock

    REQUEST_FIELDS = {
      credit_amount_cents: :credit_amount,
      threshold_amount_cents: :threshold_credits,
      product: :product_code,
      product_filter: :product_filter_code
    }.freeze

    private

    def lock_wallet(wallet)
      lock_catalog_wallet(wallet, terminated_code: "wallet_terminated")
    end

    def wallet_of(credit_allocation)
      credit_allocation.is_a?(PlanWalletCreditAllocation) ? credit_allocation.plan_wallet : credit_allocation.catalog_wallet
    end

    def activity_type(owner, event)
      if owner.is_a?(PlanWallet) || owner.is_a?(PlanWalletCreditAllocation)
        "plan_wallet_credit_allocation.#{event}"
      else
        "contract_wallet_credit_allocation.#{event}"
      end
    end

    def record_failure!(record)
      result.record_validation_failure!(record:) { REQUEST_FIELDS.fetch(it, it) }
    end
  end
end
