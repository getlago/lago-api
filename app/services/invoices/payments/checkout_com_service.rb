# frozen_string_literal: true

module Invoices
  module Payments
    class CheckoutComService < BaseService
      include Customers::PaymentProviderFinder
      include TypedResults

      PROVIDER_NAME = "Checkout.com"

      RESULTS = {
        update_payment_status: BaseResult[:payment, :invoice],
        generate_payment_url: BaseResult[:payment_url, :provider_session_id]
      }.freeze

      private

      def update_payment_status(organization_id:, status:, checkout_com_payment:, amount_cents: nil)
        payment = Payment.find_by(provider_payment_id: checkout_com_payment.id, organization_id:) ||
          create_payment(checkout_com_payment, organization_id:, amount_cents:)
        return result.not_found_failure!(resource: "checkout_com_payment") unless payment

        @invoice = payment.payable
        result.payment = payment
        result.invoice = invoice

        store_payment_method(checkout_com_payment, payment.payment_provider_customer) if status == "Captured"

        payable_payment_status = payment.payment_provider&.determine_payment_status(status)
        # Webhooks are unordered: an approval arriving after the capture must
        # not move a settled payment back to processing.
        return result if payment.payable_payment_status == "succeeded" && payable_payment_status.to_sym != :succeeded
        return result if invoice.payment_succeeded? && payable_payment_status.to_sym != :succeeded

        previously_succeeded = payment.payable_payment_status == "succeeded"
        payment.status = status
        payment.payable_payment_status = payable_payment_status
        payment.save!

        deliver_webhook if payable_payment_status.to_sym == :succeeded && !previously_succeeded

        update_invoice_payment_status(payment_status: payable_payment_status)

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end

      def generate_payment_url(invoice, _payment_intent)
        @invoice = invoice
        response = api_client.post("/hosted-payments", hosted_payment_params(
          amount_cents: invoice.total_due_amount_cents,
          currency: invoice.currency,
          reference: invoice.number.presence || invoice.id,
          metadata: {
            lago_customer_id: customer.id,
            lago_payable_id: invoice.id,
            lago_payable_type: "Invoice",
            invoice_issuing_date: invoice.issuing_date.iso8601,
            payment_type: "one-time"
          }
        ))
        result.payment_url = response.dig("_links", "redirect", "href")
        result.provider_session_id = response["id"]

        result
      rescue LagoHttpClient::HttpError => e
        result.third_party_failure!(third_party: PROVIDER_NAME, error_code: e.error_code, error_message: e.error_body)
      end

      attr_accessor :invoice

      delegate :organization, :customer, to: :invoice

      def create_payment(checkout_com_payment, organization_id:, amount_cents: nil)
        @invoice = Invoice.find_by(id: checkout_com_payment.metadata[:lago_payable_id], organization_id:)
        return unless invoice
        return unless customer.checkout_com_customer

        invoice.update!(payment_attempts: invoice.payment_attempts + 1)

        Payment.new(
          organization_id: invoice.organization_id,
          payable: invoice,
          customer:,
          payment_provider_id: checkout_com_payment_provider.id,
          payment_provider_customer_id: customer.checkout_com_customer.id,
          amount_cents: amount_cents || invoice.total_due_amount_cents,
          amount_currency: invoice.currency,
          provider_payment_id: checkout_com_payment.id
        )
      end

      def update_invoice_payment_status(payment_status:, deliver_webhook: true)
        params = {
          payment_status:,
          ready_for_payment_processing: payment_status.to_sym != :succeeded
        }

        if payment_status.to_sym == :succeeded
          params[:total_paid_amount_cents] =
            invoice.payments.where(payable_payment_status: :succeeded).sum(:amount_cents)
        end

        Invoices::UpdateService.call(
          invoice:,
          params:,
          webhook_notification: deliver_webhook
        ).raise_if_error!
      end

      def deliver_webhook
        SendWebhookJob.perform_later("payment.succeeded", result.payment)
      end

      def hosted_payment_params(amount_cents:, currency:, reference:, metadata:)
        {
          amount: ::PaymentProviders::CheckoutComProvider.to_checkout_com_amount(amount_cents, currency),
          currency: currency.upcase,
          # The first hosted payment sets up the recurring series: Checkout.com
          # stores the card and the webhook carries the instrument id used for
          # later merchant-initiated payments.
          payment_type: "Recurring",
          payment_method_configuration: {card: {store_payment_details: "enabled"}},
          "3ds": {enabled: true, challenge_indicator: "challenge_requested_mandate"},
          processing_channel_id: checkout_com_payment_provider.processing_channel_id.presence,
          reference: reference.to_s.last(30),
          customer: {email: customer.email.presence, name: customer.name.presence}.compact.presence,
          billing: billing_params,
          success_url: success_redirect_url,
          failure_url: success_redirect_url,
          cancel_url: success_redirect_url,
          metadata:
        }
      end

      def billing_params
        return if customer.country.blank?

        {address: {country: customer.country}}
      end

      def success_redirect_url
        checkout_com_payment_provider.success_redirect_url.presence ||
          ::PaymentProviders::CheckoutComProvider::SUCCESS_REDIRECT_URL
      end

      def checkout_com_payment_provider
        @checkout_com_payment_provider ||= payment_provider(customer)
      end

      def api_client
        @api_client ||= ::PaymentProviders::CheckoutCom::ApiClient.new(checkout_com_payment_provider)
      end

      def store_payment_method(checkout_com_payment, provider_customer)
        return unless provider_customer
        return if checkout_com_payment.source_id.blank?

        if checkout_com_payment.provider_customer_id.present? && provider_customer.provider_customer_id.blank?
          provider_customer.update!(provider_customer_id: checkout_com_payment.provider_customer_id)
        end

        PaymentProviderCustomers::CheckoutComService.call!(
          :update_payment_method,
          checkout_com_customer: provider_customer,
          provider_method_id: checkout_com_payment.source_id,
          provider_payment_id: checkout_com_payment.id,
          card_details: checkout_com_payment.card_details
        )
      end
    end
  end
end
