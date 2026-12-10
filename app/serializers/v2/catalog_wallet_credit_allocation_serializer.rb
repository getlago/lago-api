# frozen_string_literal: true

module V2
  class CatalogWalletCreditAllocationSerializer < ModelSerializer
    include WalletCredits

    timestamps :created_at, :updated_at, :deleted_at

    PRELOADS = [:product, {product_filter: :product}, {catalog_wallet: %i[contract customer]}].freeze
    PLAN_PRELOADS = [:product, {product_filter: :product}, {plan_wallet: :catalog_plan}].freeze

    # A list of credit allocations as the API renders it, newest first. A contract wallet's list is counted in
    # one grouped query, while a plan credit allocation never grants.
    def self.listed(relation)
      if relation.klass <= ::PlanWalletCreditAllocation
        relation.preload(PLAN_PRELOADS).order(::CursorPagination::DEFAULT_SORT)
      else
        relation.with_granted_billing_cycles.preload(PRELOADS).order(::CursorPagination::DEFAULT_SORT)
      end
    end

    def serialize
      {
        lago_id: model.id,
        lago_wallet_id: wallet.id,
        wallet_code: wallet.code,
        currency: wallet.currency,
        **owner_attributes,
        code: model.code,
        trigger: model.trigger,
        product_code: model.product_code,
        product_filter_code: model.product_filter_code,
        credit_amount: credits(model.credit_amount_cents, wallet.currency),
        threshold_credits:,
        purchase_amount_cents: model.purchase_amount_cents,
        invoice_requires_successful_payment: model.invoice_requires_successful_payment,
        billing_cycles: model.billing_cycles,
        priority: model.priority,
        **grant_counts
      }
    end

    private

    def plan_credit_allocation? = model.is_a?(::PlanWalletCreditAllocation)

    def wallet = plan_credit_allocation? ? model.plan_wallet : model.catalog_wallet

    def owner_attributes
      if plan_credit_allocation?
        {plan_code: wallet.catalog_plan.code}
      else
        {
          lago_contract_id: wallet.contract_id,
          external_contract_id: wallet.contract.external_id,
          contract_code: wallet.contract.code,
          external_customer_id: wallet.customer.external_id
        }
      end
    end

    def grant_counts
      if plan_credit_allocation?
        {}
      else
        {granted_billing_cycles:, remaining_billing_cycles:}
      end
    end

    def threshold_credits
      if model.threshold_amount_cents.nil?
        nil
      else
        credits(model.threshold_amount_cents, wallet.currency)
      end
    end

    def granted_billing_cycles
      if model.ongoing_balance?
        nil
      elsif model.has_attribute?(:granted_billing_cycles)
        model[:granted_billing_cycles]
      else
        @granted_billing_cycles ||= model.transactions.counted_grants.count
      end
    end

    def remaining_billing_cycles
      if model.billing_cycles.nil?
        nil
      else
        [model.billing_cycles - granted_billing_cycles, 0].max
      end
    end
  end
end
