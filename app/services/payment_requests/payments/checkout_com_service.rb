# frozen_string_literal: true

module PaymentRequests
  module Payments
    class CheckoutComService < BaseService
      include Customers::PaymentProviderFinder
      include Updatable
      include TypedResults

      PROVIDER_NAME = "Checkout.com"

      RESULTS = {
        generate_payment_url: BaseResult[:payment_url],
        update_payment_status: BaseResult[:payment, :payable]
      }.freeze

      private

      def generate_payment_url(payable)
        @payable = payable
        response = api_client.post("/hosted-payments", hosted_payment_params(
          amount_cents: payable.total_amount_cents,
          currency: payable.currency,
          reference: payable.id,
          metadata: {
            lago_customer_id: customer.id,
            lago_payable_id: payable.id,
            lago_payable_type: payable.class.name,
            payment_issuing_date: payable.created_at.iso8601,
            payment_type: "one-time"
          }
        ))
        result.payment_url = response.dig("_links", "redirect", "href")

        result
      rescue LagoHttpClient::HttpError => e
        result.third_party_failure!(third_party: PROVIDER_NAME, error_code: e.error_code, error_message: e.error_body)
      end

      def update_payment_status(organization_id:, status:, checkout_com_payment:, amount_cents: nil)
        payment = Payment.find_by(provider_payment_id: checkout_com_payment.id, organization_id:) ||
          create_payment(checkout_com_payment, organization_id:, amount_cents:)
        return result.not_found_failure!(resource: "checkout_com_payment") unless payment

        @payable = payment.payable
        result.payment = payment
        result.payable = payable

        store_payment_method(checkout_com_payment, payment.payment_provider_customer) if status == "Captured"

        payable_payment_status = payment.payment_provider&.determine_payment_status(status)
        return result if payment.payable_payment_status == "succeeded" && payable_payment_status.to_sym != :succeeded
        return result if payable.payment_succeeded? && payable_payment_status.to_sym != :succeeded

        payment.status = status
        payment.payable_payment_status = payable_payment_status
        payment.save!

        update_payable_payment_status(payment_status: payable_payment_status)
        update_invoices_payment_status(payment_status: payable_payment_status)
        update_invoices_paid_amount_cents(payment_status: payable_payment_status)
        reset_customer_dunning_campaign_status(payable_payment_status)

        PaymentRequestMailer.with(payment_request: payable).requested.deliver_later if payable.payment_failed?

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end

      attr_reader :payable

      delegate :organization, :customer, to: :payable

      def create_payment(checkout_com_payment, organization_id:, amount_cents: nil)
        @payable = PaymentRequest.find_by(id: checkout_com_payment.metadata[:lago_payable_id], organization_id:)
        return unless payable
        return unless customer.checkout_com_customer

        payable.increment_payment_attempts!

        Payment.new(
          organization_id: payable.organization_id,
          payable:,
          customer:,
          payment_provider_id: checkout_com_payment_provider.id,
          payment_provider_customer_id: customer.checkout_com_customer.id,
          amount_cents: amount_cents || payable.total_amount_cents,
          amount_currency: payable.currency.upcase,
          provider_payment_id: checkout_com_payment.id
        )
      end

      def update_payable_payment_status(payment_status:, deliver_webhook: true)
        UpdateService.call(
          payable: result.payable,
          params: {
            payment_status:,
            ready_for_payment_processing: !payment_status_succeeded?(payment_status)
          },
          webhook_notification: deliver_webhook
        ).raise_if_error!
      end

      def update_invoices_payment_status(payment_status:, deliver_webhook: true)
        payable.invoices.each do |invoice|
          next if invoice.payment_succeeded? && !payment_status_succeeded?(payment_status)

          Invoices::UpdateService.call(
            invoice:,
            params: {
              payment_status:,
              ready_for_payment_processing: !payment_status_succeeded?(payment_status)
            },
            webhook_notification: deliver_webhook
          ).raise_if_error!
        end
      end

      def payment_status_succeeded?(payment_status)
        payment_status.to_sym == :succeeded
      end

      def reset_customer_dunning_campaign_status(payment_status)
        return unless payment_status_succeeded?(payment_status)
        return unless payable.try(:dunning_campaign)

        customer.reset_dunning_campaign_for_currency!(payable.currency)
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
