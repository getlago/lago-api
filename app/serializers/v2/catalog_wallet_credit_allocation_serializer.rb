# frozen_string_literal: true

module V2
  class CatalogWalletCreditAllocationSerializer < ModelSerializer
    timestamps :created_at, :updated_at, :deleted_at

    PRELOADS = [:product, {product_filter: :product}, {catalog_wallet: %i[contract customer]}].freeze

    # A list of credit allocations as the API renders it: counted in one grouped query, newest first.
    def self.listed(relation) = relation.with_granted_billing_cycles.preload(PRELOADS).order(::CursorPagination::DEFAULT_SORT)

    def serialize
      {
        lago_id: model.id,
        lago_wallet_id: model.catalog_wallet_id,
        wallet_code: wallet.code,
        currency: wallet.currency,
        lago_contract_id: wallet.contract_id,
        external_contract_id: wallet.contract.external_id,
        contract_code: wallet.contract.code,
        external_customer_id: wallet.customer.external_id,
        code: model.code,
        trigger: model.trigger,
        product_code: model.product_code,
        product_filter_code: model.product_filter_code,
        credit_amount: decimal(model.credit_amount_cents),
        threshold_credits:,
        purchase_amount_cents: model.purchase_amount_cents,
        invoice_requires_successful_payment: model.invoice_requires_successful_payment,
        billing_cycles: model.billing_cycles,
        priority: model.priority,
        granted_billing_cycles:,
        remaining_billing_cycles:
      }
    end

    private

    def wallet = model.catalog_wallet

    def threshold_credits
      if model.threshold_amount_cents.nil?
        nil
      else
        decimal(model.threshold_amount_cents)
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

    def decimal(cents)
      currency = Money::Currency.new(wallet.currency)
      whole, fraction = (BigDecimal(cents) / currency.subunit_to_unit).to_s("F").split(".")

      if currency.exponent.zero?
        whole
      else
        "#{whole}.#{fraction.ljust(currency.exponent, "0")}"
      end
    end
  end
end
