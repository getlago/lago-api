# frozen_string_literal: true

module Invoices
  class FinalizePendingViesInvoiceService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:)
      @invoice = invoice

      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice
      return result if !invoice.pending? && !invoice.gated?
      return result unless invoice.tax_pending?
      if customer.tax_customer
        Invoices::ProviderTaxes::PullTaxesAndApplyJob.perform_later(invoice:) if invoice.credit_purchase_awaiting_taxes?
        return result
      end
      return result if customer.vies_check_in_progress?

      finalizes_before_payment = invoice.credit_purchase_finalizes_before_payment?

      ActiveRecord::Base.transaction do
        if invoice.contract?
          invoice.lock!
          next unless invoice.pending? && invoice.tax_pending?

          invoice.preload_contract_fee_taxes
          Credits::ApplyWalletsService.call!(invoice:, before_tax: true)
        end
        invoice.issuing_date = invoice.issuing_date_on_finalization
        invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)

        Invoices::ComputeAmountsFromFees.call!(invoice:)
        # The purchase builder applied the contract's sections; this service only adds more.
        Invoices::ApplyInvoiceCustomSectionsService.call(invoice:) unless invoice.credit_purchase?

        create_credit_note_credit if should_create_credit_note_credit?
        create_applied_prepaid_credit if should_create_applied_prepaid_credit?

        invoice.payment_status = invoice.total_amount_cents.positive? ? :pending : :succeeded
        invoice.tax_status = "succeeded"

        skip_payment_gating_for_zero_amount if invoice.subscription_payment_gated? && invoice.total_amount_cents.zero?
        restart_payment_gating_timeout if invoice.total_amount_cents.positive? && invoice.subscription_payment_gated?

        Invoices::TransitionToFinalStatusService.call(invoice:)

        invoice.save!
        Invoices::FinalizeCreditPurchaseJob.perform_after_commit(invoice) if finalizes_before_payment
        invoice.reload

        result.invoice = invoice
      end

      return result unless result.invoice

      if invoice.gated?
        # A purchase finalized before its payment requests it once finalized.
        after_commit { create_payment } unless finalizes_before_payment
      elsif invoice.finalized?
        after_commit do
          SendWebhookJob.perform_later(webhook_type, invoice)
          Utils::ActivityLog.produce(invoice, webhook_type)
          GenerateDocumentsJob.perform_later(invoice:, notify: should_deliver_email?)
          Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:) if invoice.should_sync_invoice?
          Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_later(invoice:) if invoice.should_sync_hubspot_invoice?
          create_payment
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :invoice

    def skip_payment_gating_for_zero_amount
      gated = invoice.subscriptions.find(&:payment_gated?)
      return unless gated

      Subscriptions::ActivationRules::Payment::EvaluateService.call!(
        rule: gated.activation_rules.payment.sole,
        status: :satisfied
      )
      Subscriptions::ActivationRules::ResolveSubscriptionStatusService.call!(subscription: gated)
    end

    # The timeout started at activation, while VIES held the payment back:
    # the customer only gets a full window to pay from now on.
    def restart_payment_gating_timeout
      gated = invoice.subscriptions.find(&:payment_gated?)
      return unless gated

      rule = gated.activation_rules.payment.sole
      rule.update!(expires_at: rule.compute_expires_at)
    end

    def customer
      @customer ||= invoice.customer
    end

    def should_create_credit_note_credit?
      invoice.applies_customer_credits?
    end

    # A regenerated advance_charges invoice does not use the wallets of the customer.
    def should_create_applied_prepaid_credit?
      if !invoice.applies_customer_credits? || invoice.regenerated_advance_charges?
        false
      else
        invoice.total_amount_cents&.positive?
      end
    end

    def create_credit_note_credit
      credit_result = Credits::CreditNoteService.call!(invoice:)
      invoice.total_amount_cents -= credit_result.credits.sum(&:amount_cents) if credit_result.credits
    end

    def create_applied_prepaid_credit
      prepaid_credit_result = Credits::ApplyWalletsService.call!(invoice:)
      invoice.total_amount_cents -= prepaid_credit_result.prepaid_credit_amount_cents
    end

    def should_deliver_email?
      License.premium? &&
        invoice.billing_entity.email_settings.include?("invoice.finalized")
    end

    def webhook_type
      invoice.one_off? ? "invoice.one_off_created" : "invoice.created"
    end

    def create_payment
      return if invoice.skip_automatic_payment?

      payment_method_params = if invoice.payment_method_id.present?
        {payment_method_id: invoice.payment_method_id}
      else
        {}
      end

      Invoices::Payments::CreateService.call_async(invoice:, payment_method_params:)
    end
  end
end
