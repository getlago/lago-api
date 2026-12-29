# frozen_string_literal: true

module Invoices
  class AdvanceChargesService < BaseService
    Result = BaseResult[:invoice]

    def initialize(billing_contexts:, billing_at:)
      @billing_contexts = billing_contexts
      @billing_at = billing_at

      @customer = billing_contexts&.first&.customer

      super
    end

    def call
      # Its paid fees stay without an invoice: the next run after its reactivation picks them up.
      return result if customer&.organization&.billing_paused?
      return result if pending_billing_contexts_with_fees.empty?
      return result unless Fees::RegroupingChargeService.call!(
        billing_contexts: pending_billing_contexts_with_fees
      ).regrouping_charge

      invoices = create_group_invoices

      invoices.each do |invoice|
        Invoices::FinalizeAndPublishAdvanceChargesService.call!(invoice:)
      end

      result.invoice = invoices.last

      result
    end

    private

    attr_reader :billing_contexts, :billing_at, :customer

    def pending_billing_contexts_with_fees
      return [] unless customer

      # NOTE: filter all active/terminated subscriptions having non-invoiceable (in advance) fees not yet attached to an invoice
      @pending_billing_contexts_with_fees ||= customer.subscriptions
        .where(
          id: charge_fees_resolver.call.select("DISTINCT(subscriptions.id)")
        )
        .map { |subscription| Billing::Context.from(subscription:) }
    end

    def charge_fees_resolver
      @charge_fees_resolver ||= Fees::AdvanceChargesToDatetimeFilterResolver.new(
        billing_contexts:, billing_at:
      )
    end

    # NOTE: The re-expanded subscription set (matched by external_id) can mix subscriptions that
    #       periodic billing invoices apart — e.g. a terminated and an active subscription sharing
    #       an external_id after an upgrade. Group them the same way.
    def create_group_invoices
      subscriptions = pending_billing_contexts_with_fees.map(&:subscription)

      Subscriptions::InvoiceGroupingService.call!(subscriptions:).subscription_groups.filter_map do |subscriptions_group|
        billing_contexts_group = subscriptions_group.map { |subscription| Billing::Context.from(subscription:) }
        resolutions = billing_contexts_group.map { |billing_context| resolve_payment_term(billing_context) }
        sources = resolutions.map(&:source).uniq

        create_group_invoice(
          billing_contexts_group,
          payment_term: resolutions.first.payment_term,
          payment_term_source: sources.many? ? "mixed" : sources.first
        )
      end
    end

    def resolve_payment_term(billing_context)
      PaymentTerms::ResolveService.call!(
        customer: billing_context.customer,
        subscription: billing_context.subscription,
        billing_entity: billing_context.applicable_billing_entity
      )
    end

    def create_group_invoice(billing_contexts_group, payment_term:, payment_term_source:)
      invoice = nil

      ActiveRecord::Base.transaction do
        invoice = create_generating_invoice(billing_contexts_group, payment_term:, payment_term_source:)
        Fees::AdvanceChargesService.call!(
          invoice:, billing_contexts:, billing_at:
        )

        if invoice.fees.empty?
          invoice = nil
          raise ActiveRecord::Rollback
        end

        # NOTE: We don't want to use Invoices::ComputeAmountsFromFees here
        #       because it would recompute taxes from pre-tax values. All Fees are already paid
        #       this invoice should show how much taxes were paid in total.
        Invoices::AggregateAmountsAndTaxesFromFees.call!(invoice:)

        Invoices::ApplyInvoiceCustomSectionsService.call(invoice:)

        invoice.payment_status = :succeeded
        Invoices::TransitionToFinalStatusService.call(invoice:)

        invoice.save!
      end

      invoice
    end

    def create_generating_invoice(billing_contexts_group, payment_term:, payment_term_source:)
      invoice_result = Invoices::CreateGeneratingService.call(
        customer:,
        invoice_type: :advance_charges,
        currency: billing_contexts_group.first.currency,
        datetime: billing_at, # this is an int we need to convert it
        billing_entity: billing_contexts_group.first.applicable_billing_entity,
        purchase_order_number: billing_contexts_group.first.purchase_order_number,
        payment_term:,
        payment_term_source:,
        connections: billing_contexts_group.first.connection_snapshot
      ) do |invoice|
        Invoices::CreateAdvanceChargesInvoiceService.call!(
          invoice:,
          billing_contexts_with_fees: billing_contexts_group,
          all_billing_contexts: (billing_contexts_group + billing_contexts).uniq(&:subscription_id),
          timestamp: billing_at
        )
      end

      invoice_result.raise_if_error!

      invoice_result.invoice
    end
  end
end
