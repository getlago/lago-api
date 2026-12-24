# frozen_string_literal: true

module V2
  # The agreement a customer signed: an optional plan (a plan-less contract
  # prices through directly attached rate cards), a validity window and the
  # billing anchor. There are no plan-interval fields — pricing lives on the
  # applied rate cards.
  class ContractSerializer < ModelSerializer
    timestamps :started_at, :ended_at, :terminated_at, :canceled_at, :created_at, :updated_at

    expandable :applied_rate_cards, serializer: ::V2::ContractAppliedRateCardSerializer, webhooks: true
    expandable :plan, serializer: ::V2::CatalogPlanSerializer
    # Read with_discarded, so that a deleted customer expands with its deleted_at.
    expandable :customer, serializer: ::V2::CustomerSerializer
    expandable :invoice_custom_sections, serializer: ::V2::InvoiceCustomSectionSerializer
    expandable :taxes, serializer: ::V2::TaxSerializer, webhooks: true

    def serialize
      {
        lago_id: model.id,
        external_id: model.external_id,
        code: model.code,
        lago_customer_id: model.customer_id,
        external_customer_id: model.customer.external_id,
        name: model.name,
        plan_code: model.catalog_plan&.code,
        sync_from_plan: model.sync_from_plan?,
        currency: model.currency,
        status: model.status,
        consolidate_invoice: model.consolidate_invoice,
        purchase_order_number: model.purchase_order_number,
        billing_anchor_date: format_date(model.billing_anchor_date),
        effective_billing_anchor_date: format_date(model.effective_billing_anchor_date),
        skip_invoice_custom_sections: model.skip_invoice_custom_sections,
        connections:
      }
    end

    private

    def connections
      model.connection_routing.index_by(&:category).transform_values do |routing|
        {behavior: routing.behavior, code: routing.code}
      end
    end

    # As /applied_rate_cards lists them, with what each card renders.
    def applied_rate_cards
      model.applied_rate_cards.preload(:contract, rate_card: [:product, :product_filter]).order(::CursorPagination::DEFAULT_SORT)
    end

    # Read with_discarded, so that a deleted plan expands with its deleted_at.
    def plan = model.catalog_plan

    # The contract's own kept taxes, latest linked first. Its fees fall back to its plan's without them.
    def taxes = model.taxes.merge(::Contract::AppliedTax.order(::CursorPagination::DEFAULT_SORT))

    # The selected sections, the last selected first. Their default scope leaves out a section
    # deleted while its link remains.
    def invoice_custom_sections
      model.selected_invoice_custom_sections.merge(::Contract::AppliedInvoiceCustomSection.order(::CursorPagination::DEFAULT_SORT))
    end
  end
end
