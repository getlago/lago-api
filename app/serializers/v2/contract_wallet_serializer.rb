# frozen_string_literal: true

module V2
  class ContractWalletSerializer < ModelSerializer
    include WalletScope
    include WalletCredits

    timestamps :last_ongoing_balance_sync_at, :terminated_at, :created_at, :updated_at, :deleted_at

    expandable :taxes, serializer: ::V2::TaxSerializer, webhooks: true
    expandable :metadata, serializer: ::V1::MetadataSerializer, webhooks: true
    expandable :credit_allocations, serializer: ::V2::CatalogWalletCreditAllocationSerializer

    PRELOADS = [:contract, :customer, SELECTORS_PRELOAD].freeze
    WEBHOOK_PRELOADS = [*PRELOADS, :metadata, {applied_taxes: :tax}].freeze

    def serialize
      {
        lago_id: model.id,
        lago_contract_id: model.contract_id,
        external_contract_id: model.contract.external_id,
        contract_code: model.contract.code,
        external_customer_id: model.customer.external_id,
        code: model.code,
        name: model.name,
        invoice_display_name: model.invoice_display_name,
        currency: model.currency,
        tax_application: model.tax_application,
        priority: model.priority,
        scope: scope_of(model),
        top_up_min_amount_cents: model.top_up_min_amount_cents,
        top_up_max_amount_cents: model.top_up_max_amount_cents,
        balance_cents: model.balance_cents,
        ongoing_balance_cents: model.current_ongoing_balance_cents,
        credits_balance: credits(model.balance_cents, model.currency),
        credits_ongoing_balance: credits(model.current_ongoing_balance_cents, model.currency)
      }
    end

    private

    # The kept taxes, latest linked first.
    def taxes
      if model.applied_taxes.loaded?
        model.applied_taxes.sort_by { [it.created_at, it.id] }.reverse.filter_map(&:tax)
      else
        model.taxes.merge(::CatalogWalletAppliedTax.order(::CursorPagination::DEFAULT_SORT))
      end
    end

    def credit_allocations = ::V2::CatalogWalletCreditAllocationSerializer.listed(model.credit_allocations)
  end
end
