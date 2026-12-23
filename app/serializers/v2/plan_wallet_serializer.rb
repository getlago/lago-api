# frozen_string_literal: true

module V2
  class PlanWalletSerializer < ModelSerializer
    include WalletScope

    timestamps :created_at, :updated_at, :deleted_at

    expandable :taxes, serializer: ::V2::TaxSerializer, webhooks: true
    expandable :metadata, serializer: ::V1::MetadataSerializer, webhooks: true
    expandable :credit_allocations, serializer: ::V2::CatalogWalletCreditAllocationSerializer

    PRELOADS = [:catalog_plan, SELECTORS_PRELOAD].freeze

    def serialize
      {
        lago_id: model.id,
        plan_code: model.catalog_plan.code,
        code: model.code,
        name: model.name,
        invoice_display_name: model.invoice_display_name,
        currency: model.currency,
        tax_application: model.tax_application,
        priority: model.priority,
        scope: scope_of(model),
        top_up_min_amount_cents: model.top_up_min_amount_cents,
        top_up_max_amount_cents: model.top_up_max_amount_cents
      }
    end

    private

    def taxes = WalletTaxes.for(model)

    def credit_allocations = ::V2::CatalogWalletCreditAllocationSerializer.listed(model.credit_allocations)
  end
end
