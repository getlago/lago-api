# frozen_string_literal: true

module Invoices
  module Payments
    class WhopService < BaseService
      include TypedResults

      RESULTS = {
        update_payment_status: BaseResult[:payment, :invoice],
        generate_payment_url: BaseResult[:payment_url]
      }.freeze

      private

      attr_accessor :invoice

      delegate :organization, :customer, to: :invoice

      # Whop checkout links come with their own change; until then the provider has none to offer.
      def generate_payment_url(invoice, _payment_intent)
        @invoice = invoice
        result.forbidden_failure!(code: "feature_not_supported")
      end

      def update_payment_status(payment_provider:, payment:, whop_payment_id:, status:, amount_cents:, currency:, metadata:, voidable: false)
        @invoice = payment.payable
        result.payment = payment
        result.invoice = invoice

        payable_payment_status = payment_provider.determine_payment_status(status).to_s
        updated = ::PaymentProviders::Whop::Payments::ApplyStatusService.call!(
          payment:, whop_payment_id:, status:, payable_payment_status:, voidable:
        ).updated
        return result unless updated
        unless invoice_payable?
          # A charge Lago had failed can still be collected after the invoice was settled another way.
          deliver_mismatch("duplicate_payment", whop_payment_id, payment.amount_cents, payment.amount_currency) if payable_payment_status == "succeeded"
          return result
        end

        deliver_success(payment) if payable_payment_status == "succeeded"
        update_invoice_payment_status(payable_payment_status)

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      end

      def deliver_success(payment)
        SendWebhookJob.perform_later("payment.succeeded", payment)
        PaymentReceipts::CreateJob.perform_later(payment) if organization.issue_receipts_enabled?
        Integrations::Aggregator::Payments::CreateJob.perform_later(payment:) if payment.should_sync_payment?
      end

      def invoice_payable?
        !(invoice.payment_succeeded? || invoice.voided? || invoice.closed?)
      end

      def update_invoice_payment_status(payable_payment_status)
        params = {
          payment_status: (payable_payment_status == "processing") ? :pending : payable_payment_status,
          ready_for_payment_processing: %w[pending failed].include?(payable_payment_status)
        }

        if payable_payment_status == "succeeded"
          params[:total_paid_amount_cents] = invoice.payments.where(payable_payment_status: :succeeded).sum(:amount_cents)
        end

        Invoices::UpdateService.call!(invoice:, params:, webhook_notification: payable_payment_status == "succeeded")
      end

      def deliver_mismatch(error_code, whop_payment_id, amount_cents, currency)
        DeliverErrorWebhookService.call_async(invoice, {
          provider_customer_id: customer.whop_customer&.provider_customer_id,
          provider_error: {
            message: "Whop payment #{whop_payment_id} collected #{Money.from_cents(amount_cents.to_i, currency)} #{currency} for the invoice",
            error_code:
          }
        })
        result
      end
    end
  end
end
