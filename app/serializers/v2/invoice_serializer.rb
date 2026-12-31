# frozen_string_literal: true

module V2
  # An invoice billed from the product catalog: it names the contracts its
  # fees came from, not the v1 subscriptions and billing periods.
  class InvoiceSerializer < ModelSerializer
    timestamps :payment_dispute_lost_at, :voided_at, :created_at, :updated_at

    # Webhooks and activity logs leave out the fees, so that their size does not grow with the
    # invoice, except on a credit purchase invoice, which holds a single fee (`#webhook_includes`).
    # They leave out the customer too: a consumer reads it through the API.
    expandable :fees, serializer: ::V2::FeeSerializer
    expandable :applied_taxes, serializer: ::V2::Invoices::AppliedTaxSerializer, webhooks: true
    expandable :customer, serializer: ::V2::CustomerSerializer
    expandable :contracts, serializer: ::V2::ContractSerializer, webhooks: true
    expandable :applied_invoice_custom_sections, serializer: ::V2::Invoices::AppliedInvoiceCustomSectionSerializer, webhooks: true
    expandable :error_details, serializer: ::V2::ErrorDetailSerializer, webhooks: true
    expandable :applied_wallet_credits, serializer: ::V2::Invoices::AppliedWalletCreditSerializer

    def webhook_includes = model.credit_purchase? ? [:fees, *super] : super

    def serialize
      payload = {
        lago_id: model.id,
        number: model.number,
        invoice_type:,
        status: model.status,
        payment_status: model.payment_status,
        billing_entity_code: model.billing_entity.code,
        lago_customer_id: model.customer_id,
        external_customer_id: model.customer.external_id,
        currency: model.currency,
        issuing_date: format_date(model.issuing_date),
        payment_due_date: format_date(model.payment_due_date),
        payment_overdue: model.payment_overdue,
        purchase_order_number: model.purchase_order_number,
        fees_amount_cents: model.fees_amount_cents,
        sub_total_excluding_taxes_amount_cents: model.sub_total_excluding_taxes_amount_cents,
        taxes_amount_cents: model.taxes_amount_cents,
        sub_total_including_taxes_amount_cents: model.sub_total_including_taxes_amount_cents,
        credit_notes_amount_cents: model.credit_notes_amount_cents,
        total_amount_cents: model.total_amount_cents,
        total_offsetted_credit_note_amount_cents: model.offset_amount_cents,
        total_paid_amount_cents: model.total_paid_amount_cents,
        total_due_amount_cents: model.total_due_amount_cents,
        pdf_url: model.file_url,
        xml_url: model.xml_url
      }
      if model.contract?
        payload[:wallet_credits_before_tax_amount_cents] = model.prepaid_credit_before_tax_amount_cents
        payload[:wallet_credits_after_tax_amount_cents] = model.prepaid_credit_after_tax_amount_cents
      end
      payload
    end

    private

    def invoice_type
      model.advance_charges? ? "advance_fees" : model.invoice_type
    end

    def fees
      model.catalog_fees.preload(::V2::FeeSerializer::PRELOADS).order(:created_at, :id)
    end

    def applied_taxes
      model.applied_taxes.order(:created_at, :id)
    end

    # Fee provenance, not Invoice#contracts: a per-event pay-in-advance invoice
    # has no billing segment linking it to the contract.
    def contracts
      Contract
        .where(organization_id: model.organization_id, id: model.fees.where.not(contract_id: nil).select(:contract_id))
        .preload({customer: :billing_entity}, :catalog_plan)
        .order(:created_at, :id)
    end

    def applied_invoice_custom_sections
      model.applied_invoice_custom_sections.order(:created_at, :id)
    end

    def error_details
      model.error_details.order(:created_at, :id)
    end

    def applied_wallet_credits
      InvoiceAppliedWalletCreditsQuery.call!(invoice: model).applied_wallet_credits
    end
  end
end
