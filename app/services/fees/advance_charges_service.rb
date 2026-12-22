# frozen_string_literal: true

module Fees
  class AdvanceChargesService < BaseService
    Result = BaseResult

    def initialize(invoice:, billing_contexts:, billing_at:, metered_items: [], recovery_fees: nil)
      @invoice = invoice
      @billing_contexts = billing_contexts
      @billing_at = billing_at
      @metered_items = metered_items
      @recovery_fees = recovery_fees

      super
    end

    def call
      if metered_items.empty?
        attach_charge_fees
      else
        attach_product_fees
      end

      result
    end

    private

    attr_reader :invoice, :billing_contexts, :billing_at, :metered_items, :recovery_fees

    def attach_charge_fees
      if RegroupingChargeService.call!(billing_contexts: invoice_billing_contexts).regrouping_charge
        charge_fees.update_all(invoice_id: invoice.id, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      end
    end

    def charge_fees
      # Eligibility uses the original billing run; attachment is limited to this invoice's group.
      resolver = AdvanceChargesToDatetimeFilterResolver.new(billing_contexts:, billing_at:)

      resolver.call.where(subscription_id: invoice_billing_contexts.map(&:subscription_id))
    end

    def invoice_billing_contexts
      @invoice_billing_contexts ||= invoice.subscriptions.map { |subscription| Billing::Context.from(subscription:) }
    end

    def attach_product_fees
      regrouped_metered_items = metered_items.select(&:regroup_paid_fees_invoice?)
      return if regrouped_metered_items.empty?

      fees = if recovery_fees
        recovery_fees.where(billing_entity_id: invoice.billing_entity_id)
      else
        AdvanceChargesToDatetimeFilterResolver.new(billing_contexts:, billing_at:, metered_items: regrouped_metered_items).call
      end

      fees.update_all(invoice_id: invoice.id, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
