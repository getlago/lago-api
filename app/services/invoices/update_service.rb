# frozen_string_literal: true

module Invoices
  class UpdateService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:, params:, webhook_notification: false, provider_update: false, payment_refused: false)
      @invoice = invoice
      @params = params
      @webhook_notification = webhook_notification
      @provider_update = provider_update
      @payment_refused = payment_refused

      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") if invoice.nil?
      return result.not_allowed_failure!(code: "metadata_on_draft_invoice") if invoice.draft? && params[:metadata]

      if params.key?(:payment_status) && !valid_payment_status?(params[:payment_status])
        return result.single_validation_failure!(
          field: :payment_status,
          error_code: "value_is_invalid",
          meta: {allowed_values: Invoice::PAYMENT_STATUS.map(&:to_s)}
        )
      end

      unless valid_metadata_count?(metadata: params[:metadata])
        return result.single_validation_failure!(
          field: :metadata,
          error_code: "invalid_count"
        )
      end

      if params.key?(:payment_status) && (invoice.credit_purchase? || unsuccessful_provider_update?)
        invoice.with_lock("FOR NO KEY UPDATE") { update_locked_invoice }
      else
        update_invoice
      end
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, "index_invoice_metadata_on_invoice_id_and_key" => :key)
    end

    private

    attr_reader :invoice, :params, :webhook_notification, :provider_update, :payment_refused

    def unsuccessful_provider_update?
      provider_update && params[:payment_status].to_s != "succeeded"
    end

    def update_locked_invoice
      # Another payment can settle the invoice after the provider handler reads it but before this lock.
      if unsuccessful_provider_update? && invoice.payment_succeeded?
        result.invoice = invoice
        return result
      end

      # A queued job resolves the current failure, even if a different attempt enqueued it.
      status = params[:payment_status].to_s
      if invoice.credit_purchase? && invoice.payment_status != status
        invoice.credit_purchase_payment_refused = status == "failed" && payment_refused
      end

      update_invoice
    end

    def update_invoice
      old_payment_status = invoice.payment_status
      invoice.payment_status = params[:payment_status] if params.key?(:payment_status)

      if invoice.draft? && (old_payment_status != invoice.payment_status)
        return result.not_allowed_failure!(code: "payment_status_update_on_draft_invoice")
      end

      if invoice.credit_purchase? && invoice.failed? && (old_payment_status != invoice.payment_status)
        return result.forbidden_failure!(code: "payment_status_update_on_failed_invoice")
      end

      if params.key?(:ready_for_payment_processing) && !invoice.voided?
        invoice.ready_for_payment_processing = params[:ready_for_payment_processing]
      end

      if params.key?(:total_paid_amount_cents) && params[:total_paid_amount_cents].present?
        invoice.total_paid_amount_cents = params[:total_paid_amount_cents]
      end

      ActiveRecord::Base.transaction do
        if invoice.payment_overdue? && invoice.payment_succeeded?
          invoice.payment_overdue = false

          if invoice.payment_requests.where.not(dunning_campaign_id: nil).exists?
            invoice.customer.reset_dunning_campaign_for_currency!(invoice.currency)
          end
        end

        invoice.save!

        Invoices::Metadata::UpdateService.call(invoice:, params: params[:metadata]) if params[:metadata]
      end

      schedule_post_processing_jobs(old_payment_status)

      result.invoice = invoice
      result
    end

    def schedule_post_processing_jobs(old_payment_status)
      if params.key?(:payment_status)
        handle_prepaid_credits(params[:payment_status])
        handle_payment_gated_activation(params[:payment_status])
        handle_credit_purchase_payment
        update_fees_payment_status
        expire_open_checkout_urls(old_payment_status)
        cancel_open_provider_payment(old_payment_status)
        if old_payment_status != params[:payment_status] && invoice.visible?
          deliver_webhook
          log_activity
        end
      end
      update_hubspot_invoice if invoice.should_update_hubspot_invoice?
    end

    # when the invoice is settled, cancel any still-open hosted checkout session
    def expire_open_checkout_urls(old_payment_status)
      return unless invoice.payment_succeeded?
      return if old_payment_status.to_s == "succeeded"
      return unless PaymentIntent.active.exists?(invoice:)

      PaymentIntents::ExpireJob.perform_after_commit(invoice)
    end

    # when the invoice is settled outside the provider (manual payment, credit note, payment request),
    # cancel the provider payment still waiting for funds so it cannot collect a second time
    def cancel_open_provider_payment(old_payment_status)
      return unless invoice.payment_succeeded?
      return if old_payment_status.to_s == "succeeded"

      payment = invoice.payments.where(payable_payment_status: %w[pending processing]).first

      if payment
        PaymentProviders::CancelPaymentJob.perform_after_commit(payment)
      end
    end

    def update_fees_payment_status
      Invoices::UpdateFeesPaymentStatusJob.perform_after_commit(invoice)
    end

    def update_hubspot_invoice
      Integrations::Aggregator::Invoices::Hubspot::UpdateJob.perform_after_commit(invoice:)
    end

    def log_activity
      Utils::ActivityLog.produce_after_commit(invoice, "invoice.payment_status_updated")
    end

    def valid_payment_status?(payment_status)
      Invoice::PAYMENT_STATUS.include?(payment_status&.to_sym)
    end

    def handle_prepaid_credits(payment_status)
      return unless invoice.invoice_type&.to_sym == :credit
      return unless %i[succeeded failed].include?(payment_status.to_sym)

      Invoices::PrepaidCreditJob.perform_after_commit(invoice, payment_status.to_sym)
    end

    def handle_payment_gated_activation(payment_status)
      return unless invoice.subscription_gated?
      return unless %i[succeeded failed].include?(payment_status.to_sym)

      subscription = invoice.subscriptions.find(&:incomplete?)
      return unless subscription

      Subscriptions::ActivationRules::Payment::ResolveJob
        .perform_after_commit(subscription, invoice, payment_status.to_sym)
    end

    def handle_credit_purchase_payment
      return unless invoice.credit_purchase?
      return unless invoice.open? || invoice.closed? || invoice.finalized?

      # A retry can recover a lost job. The purchase lock protects the transition and its webhooks.
      if invoice.payment_succeeded? || invoice.payment_failed?
        Invoices::ResolveCreditPurchasePaymentJob.perform_after_commit(invoice, invoice.payment_status.to_sym)
      end
    end

    def valid_metadata_count?(metadata:)
      return true if metadata.blank?
      return true if metadata.count <= ::Metadata::InvoiceMetadata::COUNT_PER_INVOICE

      false
    end

    def deliver_webhook
      return unless webhook_notification

      SendWebhookJob.perform_after_commit("invoice.payment_status_updated", invoice)
    end
  end
end
