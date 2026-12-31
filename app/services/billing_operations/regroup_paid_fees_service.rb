# frozen_string_literal: true

module BillingOperations
  class RegroupPaidFeesService < BaseService
    Result = BaseResult[:invoice, :billed_operations]
    EmptyInvoice = Class.new(StandardError)

    def initialize(customer:, segments_by_operation:)
      @customer = customer
      @segments_by_operation = segments_by_operation
      super
    end

    def call
      result.billed_operations = []
      segments = segments_by_operation.values.flatten(1)
      return result if segments.empty?

      operations = segments_by_operation.keys
      contract = segments.first.contract
      billing_at = operations.first.billing_at
      items = segments.map { ::Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: it) }
      contexts = segments.map { Billing::Context.for_contract_rate_card(it.contract_rate_card) }

      if operations.first.late_payment?
        recovery_fees = ::Fees::AdvanceChargesToDatetimeFilterResolver.new(
          billing_contexts: contexts, billing_at:, metered_items: items
        ).late_payment_fees
        # Simultaneous payments have one recovery each. Take one original issuer per pass.
        billing_entity = customer.organization.all_billing_entities.where(id: recovery_fees.select(:billing_entity_id)).order(:id).first
        return result unless billing_entity
      else
        billing_entity = contract.applicable_billing_entity
      end

      ActiveRecord::Base.transaction(requires_new: true) do
        invoice = Invoices::CreateGeneratingService.call!(
          customer:, invoice_type: :advance_charges, currency: segments.first.currency,
          datetime: segments.first.billing_at, skip_charges: true, billing_entity:,
          purchase_order_number: contract.purchase_order_number,
          connections: contract.connection_snapshot
        ).invoice
        ::Fees::AdvanceChargesService.call!(
          invoice:, billing_contexts: contexts, metered_items: items, billing_at:, recovery_fees:
        )
        billed_card_ids = invoice.fees.reload.map(&:contract_rate_card_id).to_set
        raise EmptyInvoice if billed_card_ids.empty?

        Invoices::AggregateAmountsAndTaxesFromFees.call!(invoice:)
        Invoices::ApplyInvoiceCustomSectionsService.call!(
          invoice:, resources: segments.map(&:contract).uniq.map do |resource|
            Invoices::ApplyInvoiceCustomSectionsService::Resource.from(resource:)
          end
        )
        invoice.update!(payment_status: :succeeded)

        result.invoice = invoice
        # Processing selects one periodic operation per card; its same-day additions cannot add a second regroup.
        result.billed_operations = operations.select { billed_card_ids.include?(it.contract_rate_card_id) }
      end

      result
    rescue EmptyInvoice
      result
    end

    private

    attr_reader :customer, :segments_by_operation
  end
end
