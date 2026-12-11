# frozen_string_literal: true

module PaymentRequests
  module Payments
    class WhopService < BaseService
      include Updatable
      include TypedResults

      RESULTS = {
        generate_payment_url: BaseResult[:payment_url],
        update_payment_status: BaseResult[:payment, :payable]
      }.freeze

      private

      attr_reader :payable

      delegate :organization, :customer, to: :payable

      # Whop checkout links come with their own change; until then the provider has none to offer.
      def generate_payment_url(payable)
        @payable = payable
        result.forbidden_failure!(code: "feature_not_supported")
      end

      def update_payment_status(payment_provider:, payment:, whop_payment_id:, status:, amount_cents:, currency:, metadata:, voidable: false)
        @payable = payment.payable
        result.payment = payment
        result.payable = payable

        payable_payment_status = payment_provider.determine_payment_status(status).to_s
        updated = ::PaymentProviders::Whop::Payments::ApplyStatusService.call!(
          payment:, whop_payment_id:, status:, payable_payment_status:, voidable:
        ).updated
        return result unless updated

        if payable.payment_succeeded?
          # A charge Lago had failed can still be collected after the request was settled another way.
          deliver_mismatch("duplicate_payment", whop_payment_id, payment.amount_cents, payment.amount_currency) if payable_payment_status == "succeeded"
          return result
        end

        PaymentReceipts::CreateJob.perform_later(payment) if payable_payment_status == "succeeded" && organization.issue_receipts_enabled?
        update_payable(payable_payment_status)

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end

      def update_payable(payable_payment_status)
        # Payables have no processing status: an attempt still clearing leaves them pending, and not open to dunning.
        payment_status = (payable_payment_status == "processing") ? "pending" : payable_payment_status
        ready_for_payment_processing = %w[pending failed].include?(payable_payment_status)

        UpdateService.call(
          payable:,
          params: {payment_status:, ready_for_payment_processing:},
          webhook_notification: true
        ).raise_if_error!

        payable.invoices.each do |invoice|
          next if invoice.payment_succeeded?

          Invoices::UpdateService.call(
            invoice:,
            params: {payment_status:, ready_for_payment_processing:},
            webhook_notification: true
          ).raise_if_error!
        end

        update_invoices_paid_amount_cents(payment_status: payable_payment_status)

        if payable_payment_status == "succeeded" && payable.try(:dunning_campaign)
          customer.reset_dunning_campaign_for_currency!(payable.currency)
        end

        PaymentRequestMailer.with(payment_request: payable).requested.deliver_later if payable.reload.payment_failed?
      end

      def deliver_mismatch(error_code, whop_payment_id, amount_cents, currency)
        SendWebhookJob.perform_later(
          "payment_request.payment_failure",
          payable,
          provider_customer_id: customer.whop_customer&.provider_customer_id,
          provider_error: {
            message: "Whop payment #{whop_payment_id} collected #{Money.from_cents(amount_cents.to_i, currency)} #{currency} for the payment request",
            error_code:
          }
        )
        result
      end
    end
  end
end
