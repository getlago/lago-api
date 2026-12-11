# frozen_string_literal: true

module Invoices
  module Payments
    class AdyenService < BaseService
      include TypedResults

      PROVIDER_NAME = "Adyen"

      RESULTS = {
        update_payment_status: BaseResult[:payment, :invoice],
        generate_payment_url: BaseResult[:payment_url]
      }.freeze

      private

      def update_payment_status(organization_id:, provider_payment_id:, status:, amount_cents: nil, metadata: {})
        payment = if metadata[:payment_type] == "one-time"
          create_payment(organization_id:, provider_payment_id:, amount_cents:, metadata:)
        else
          Payment.find_by(provider_payment_id:, organization_id:)
        end
        return result unless result.success?
        return result.not_found_failure!(resource: "adyen_payment") unless payment

        result.payment = payment
        result.invoice = payment.payable
        return result if payment.payable.payment_succeeded?

        payment.status = status

        payable_payment_status = payment.payment_provider&.determine_payment_status(payment.status)
        payment.payable_payment_status = payable_payment_status
        payment.save!

        deliver_webhook if payable_payment_status.to_sym == :succeeded
        Integrations::Aggregator::Payments::CreateJob.perform_later(payment:) if payment.should_sync_payment?

        update_invoice_payment_status(payment_status: payable_payment_status)

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end

      def generate_payment_url(invoice, payment_intent)
        @invoice = invoice
        res = client.checkout.payment_links_api.payment_links(
          Lago::Adyen::Params.new(payment_url_params(payment_intent)).to_h,
          headers: {"Idempotency-Key" => payment_intent.id}
        )

        # GeneratePaymentUrlService delivers the error webhook of a third-party failure.
        if res.status >= 400
          return result.third_party_failure!(
            third_party: PROVIDER_NAME,
            error_code: res.response["errorType"],
            error_message: res.response["message"]
          )
        end

        result.payment_url = res.response["url"]

        result
      rescue Adyen::AdyenError => e
        result.third_party_failure!(third_party: PROVIDER_NAME, error_code: e.code, error_message: e.msg)
      end

      attr_accessor :invoice

      delegate :organization, :customer, to: :invoice

      def create_payment(organization_id:, provider_payment_id:, metadata:, amount_cents: nil)
        # NOTE: Invoice does not belong to this lago organization
        #       It means the same Adyen credentials are used for multiple organizations
        @invoice = Invoice.find_by(id: metadata[:lago_invoice_id], organization_id:)
        return result.not_found_failure!(resource: "invoice") unless invoice

        increment_payment_attempts

        Payment.new(
          organization_id: invoice.organization_id,
          payable: invoice,
          customer:,
          payment_provider_id: adyen_payment_provider.id,
          payment_provider_customer_id: adyen_customer.id,
          amount_cents: amount_cents || invoice.total_due_amount_cents,
          amount_currency: invoice.currency.upcase,
          provider_payment_id:
        )
      end

      def client
        @client ||= Adyen::Client.new(
          api_key: adyen_payment_provider.api_key,
          env: adyen_payment_provider.environment,
          live_url_prefix: adyen_payment_provider.live_prefix
        )
      end

      def success_redirect_url
        adyen_payment_provider.success_redirect_url.presence || ::PaymentProviders::AdyenProvider::SUCCESS_REDIRECT_URL
      end

      def adyen_payment_provider
        @adyen_payment_provider ||= invoice.payment_provider
      end

      def adyen_customer
        @adyen_customer ||=
          invoice.collected_through_payment_connection? ? invoice.payment_provider_customer : customer.adyen_customer
      end

      def payment_url_params(payment_intent)
        prms = {
          reference: invoice.number,
          amount: {
            value: ::PaymentProviders::AdyenProvider.to_adyen_amount(invoice.total_due_amount_cents, invoice.currency),
            currency: invoice.currency.upcase
          },
          merchantAccount: adyen_payment_provider.merchant_account,
          returnUrl: success_redirect_url,
          shopperReference: customer.external_id,
          storePaymentMethodMode: "enabled",
          recurringProcessingModel: "UnscheduledCardOnFile",
          expiresAt: payment_intent.expires_at.iso8601,
          metadata: {
            lago_customer_id: customer.id,
            lago_invoice_id: invoice.id,
            invoice_issuing_date: invoice.issuing_date.iso8601,
            invoice_type: invoice.invoice_type,
            payment_type: "one-time"
          }
        }
        prms[:shopperEmail] = customer.email if customer.email
        prms
      end

      def update_invoice_payment_status(payment_status:, deliver_webhook: true)
        @invoice = result.invoice

        params = {
          payment_status:,
          ready_for_payment_processing: payment_status.to_sym != :succeeded
        }

        if payment_status.to_sym == :succeeded
          total_paid_amount_cents = invoice.payments.where(payable_payment_status: :succeeded).sum(:amount_cents)
          params[:total_paid_amount_cents] = total_paid_amount_cents
        end

        result = Invoices::UpdateService.call(
          invoice:,
          params:,
          webhook_notification: deliver_webhook
        )
        result.raise_if_error!
      end

      def increment_payment_attempts
        invoice.update!(payment_attempts: invoice.payment_attempts + 1)
      end

      def deliver_webhook
        SendWebhookJob.perform_later("payment.succeeded", result.payment)
      end
    end
  end
end
