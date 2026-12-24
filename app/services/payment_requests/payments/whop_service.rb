# frozen_string_literal: true

module PaymentRequests
  module Payments
    class WhopService < BaseService
      include Customers::PaymentProviderFinder
      include Updatable
      include TypedResults

      PROVIDER_NAME = "Whop"

      RESULTS = {
        generate_payment_url: BaseResult[:payment_url],
        update_payment_status: BaseResult[:payment, :payable]
      }.freeze

      private

      attr_reader :payable

      delegate :organization, :customer, to: :payable

      def generate_payment_url(payable)
        @payable = payable

        result.payment_url = ::PaymentProviders::Whop::Payments::CreateCheckoutLinkService.call!(
          payment_provider: payment_provider(customer),
          payable:,
          amount_cents: payable.total_amount_cents,
          title: "#{organization.name} - Payment request for #{payable.invoices.pluck(:number).join(", ")}"
        ).payment_url
        result
      rescue LagoHttpClient::HttpError => e
        result.third_party_failure!(third_party: PROVIDER_NAME, error_code: e.error_code, error_message: e.error_body)
      end

      # A checkout link payment has no Lago payment until Whop collects it.
      def update_payment_status(payment_provider:, payment:, whop_payment_id:, status:, amount_cents:, currency:, metadata:, voidable: false)
        return record_checkout_payment(payment_provider, whop_payment_id, status:, amount_cents:, currency:, metadata:) unless payment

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
            provider_update: true,
            payment_refused: result.payment.provider_refused?,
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

      def record_checkout_payment(payment_provider, whop_payment_id, status:, amount_cents:, currency:, metadata:)
        return result unless payment_provider.determine_payment_status(status) == :succeeded

        @payable = PaymentRequest.find_by(id: metadata["lago_payable_id"], organization_id: payment_provider.organization_id)
        return result unless payable
        return deliver_mismatch("currency_mismatch", whop_payment_id, amount_cents, currency) unless currency.casecmp?(payable.currency)

        settled = payable.payment_succeeded?
        amount_owed = settled ? 0 : payable.total_amount_cents
        return deliver_mismatch("amount_mismatch", whop_payment_id, amount_cents, currency) if amount_cents.to_i < amount_owed

        # Money Whop collected is always recorded, even on a request settled another way meanwhile, so it can be
        # refunded: the request is left as it is and the merchant is told.
        payment = ApplicationRecord.transaction do
          payable.increment_payment_attempts! unless settled

          Payment.new(
            organization_id: payable.organization_id,
            payable:,
            customer:,
            payment_provider_id: payment_provider.id,
            payment_provider_customer_id: customer.whop_customer&.id,
            amount_cents: settled ? amount_cents : amount_owed,
            amount_currency: payable.currency,
            status: "pending"
          ).tap do |new_payment|
            ::PaymentProviders::Whop::Payments::ApplyStatusService.call!(
              payment: new_payment, whop_payment_id:, status:, payable_payment_status: "succeeded"
            )
          end
        end

        result.payment = payment
        result.payable = payable
        return deliver_mismatch("duplicate_payment", whop_payment_id, amount_cents, currency) if settled

        deliver_mismatch("overpayment", whop_payment_id, amount_cents, currency) if amount_cents > amount_owed
        PaymentReceipts::CreateJob.perform_later(payment) if organization.issue_receipts_enabled?
        update_payable("succeeded")

        result
      rescue ActiveRecord::RecordNotUnique => e
        raise unless violated_unique_index(e) == "index_payments_on_provider_payment_id_and_payment_provider_id"

        result.payment = Payment.find_by(provider_payment_id: whop_payment_id, payment_provider_id: payment_provider.id)
        result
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
