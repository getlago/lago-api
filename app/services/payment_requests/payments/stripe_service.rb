# frozen_string_literal: true

module PaymentRequests
  module Payments
    class StripeService < BaseService
      include Customers::PaymentProviderFinder
      include Updatable
      include TypedResults

      PROVIDER_NAME = "Stripe"

      RESULTS = {
        generate_payment_url: BaseResult[:payment_url],
        update_payment_status: BaseResult[:payment, :payable]
      }.freeze

      private

      def generate_payment_url(payable)
        @payable = payable
        result_url = ::Stripe::Checkout::Session.create(
          payment_url_payload,
          {
            api_key: stripe_api_key
          }
        )

        result.payment_url = result_url["url"]

        result
      rescue ::Stripe::CardError, ::Stripe::InvalidRequestError, ::Stripe::AuthenticationError, Stripe::PermissionError => e
        result.third_party_failure!(third_party: PROVIDER_NAME, error_code: e.code, error_message: e.message)
      end

      def update_payment_status(organization_id:, status:, stripe_payment:, amount_cents: nil)
        payment = Payment.find_by(provider_payment_id: stripe_payment.id, organization_id:)

        if !payment && stripe_payment.metadata[:payment_type] == "one-time"
          # NOTE: Payment Request does not belong to this lago organization
          #       It means the same Stripe secret key is used for multiple organizations
          payment_request = PaymentRequest.find_by(id: stripe_payment.metadata[:lago_payable_id], organization_id:)
          return result unless payment_request

          payment = create_payment(stripe_payment, payable: payment_request)
        end

        payment ||= handle_missing_payment(organization_id, stripe_payment)

        return result unless payment

        if payment.payable.payment_succeeded?
          if payment.persisted?
            @payable = payment.payable
            result.payment = payment
            result.payable = @payable
          end

          return result
        end

        processing = status == "processing"
        payment.status = status

        payable_payment_status = payment.payment_provider&.determine_payment_status(payment.status)
        payment.payable_payment_status = payable_payment_status
        payment.save!

        @payable = payment.payable
        result.payment = payment
        result.payable = @payable

        update_payable_payment_status(payment_status: payable_payment_status, processing:)
        update_invoices_payment_status(payment_status: payable_payment_status, processing:)
        update_invoices_paid_amount_cents(payment_status: payable_payment_status)
        reset_customer_dunning_campaign_status(payable_payment_status)

        PaymentRequestMailer.with(payment_request: payment.payable).requested.deliver_later if result.payable.payment_failed?

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue ActiveRecord::RecordNotUnique
        # NOTE: Another writer (a parallel webhook worker, or PaymentProviders::Stripe::Payments::CreateService)
        #       committed the Payment first. Return the persisted row so the
        #       caller can still enqueue downstream side effects (e.g. SetPaymentMethodAndCreateReceiptJob).
        payment = Payment.find_by(provider_payment_id: stripe_payment.id, organization_id:)
        if payment
          @payable = payment.payable
          result.payment = payment
          result.payable = @payable
        end
        result
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end

      attr_reader :payable

      delegate :organization, :customer, to: :payable

      def success_redirect_url
        stripe_payment_provider.success_redirect_url.presence ||
          ::PaymentProviders::StripeProvider::SUCCESS_REDIRECT_URL
      end

      def stripe_api_key
        stripe_payment_provider.secret_key
      end

      def description
        desc = "#{customer.billing_entity.name} - Overdue invoices"

        if payable.invoices.one?
          "#{desc}: #{payable.invoices.first.number}"
        else
          desc
        end
      end

      def update_payable_payment_status(payment_status:, deliver_webhook: true, processing: false)
        UpdateService.call(
          payable: result.payable,
          params: {
            payment_status:,
            # NOTE: A proper `processing` payment status should be introduced for payment_requests
            ready_for_payment_processing: !processing && !payment_status_succeeded?(payment_status)
          },
          webhook_notification: deliver_webhook
        ).raise_if_error!
      end

      def update_invoices_payment_status(payment_status:, deliver_webhook: true, processing: false)
        result.payable.invoices.each do |invoice|
          next if invoice.payment_succeeded? && !payment_status_succeeded?(payment_status)

          Invoices::UpdateService.call(
            invoice: invoice,
            params: {
              payment_status:,
              # NOTE: A proper `processing` payment status should be introduced for invoices
              ready_for_payment_processing: !processing && !payment_status_succeeded?(payment_status)
            },
            webhook_notification: deliver_webhook
          ).raise_if_error!
        end
      end

      def line_items
        payable.invoices.map do |invoice|
          {
            quantity: 1,
            price_data: {
              currency: invoice.currency.downcase,
              unit_amount: ::PaymentProviders::StripeProvider.to_stripe_amount(invoice.total_due_amount_cents, invoice.currency),
              product_data: {name: invoice.number}
            }
          }
        end
      end

      def payment_url_payload
        payload = {
          line_items: line_items,
          mode: "payment",
          success_url: success_redirect_url,
          customer: customer.stripe_customer.provider_customer_id,
          payment_method_types: customer.stripe_customer.provider_payment_methods,
          payment_intent_data: {
            description:,
            metadata: {
              lago_customer_id: customer.id,
              lago_payable_id: payable.id,
              lago_payable_type: payable.class.name,
              payment_type: "one-time"
            }
          }
        }

        if stripe_payment_provider.require_terms_of_service_consent
          payload[:consent_collection] = {terms_of_service: "required"}
        end

        payload
      end

      def handle_missing_payment(organization_id, stripe_payment)
        # NOTE: Payment was not initiated by lago
        return unless stripe_payment.metadata&.key?(:lago_payable_id)

        # NOTE: Payment Request does not belong to this lago organization
        #       It means the same Stripe secret key is used for multiple organizations
        payment_request = PaymentRequest.find_by(id: stripe_payment.metadata[:lago_payable_id], organization_id:)
        return unless payment_request

        # NOTE: An indeterminate Stripe error (a 500) left the Payment without its intent id,
        #       even when the charge went through: reconcile that Payment rather than drop the event.
        adopted_payment = find_payment_without_provider_id(payment_request, stripe_payment) unless payment_request.payment_succeeded?
        return adopted_payment if adopted_payment

        # NOTE: Payment Request exists but payment status is failed
        return if payment_request.payment_failed?

        # NOTE: For some reason payment is missing in the database... (killed sidekiq job, etc.)
        #       We have to recreate it from the received data
        create_payment(stripe_payment, payable: payment_request)
      end

      def find_payment_without_provider_id(payment_request, stripe_payment)
        payment = payment_request.payments.find_by(id: stripe_payment.metadata[:lago_payment_id], provider_payment_id: nil)
        return unless payment

        payment.provider_payment_id = stripe_payment.id
        payment
      end

      def create_payment(stripe_payment, payable:)
        @payable = payable
        @payable.increment_payment_attempts!

        Payment.new(
          organization_id: @payable.organization_id,
          payable: @payable,
          customer:,
          payment_provider_id: stripe_payment_provider.id,
          payment_provider_customer_id: customer.stripe_customer.id,
          amount_cents: @payable.total_amount_cents,
          amount_currency: @payable.currency,
          provider_payment_id: stripe_payment.id
        )
      end

      def deliver_error_webhook(stripe_error)
        DeliverErrorWebhookService.call_async(payable, {
          provider_customer_id: customer.stripe_customer.provider_customer_id,
          provider_error: {
            message: stripe_error.message,
            error_code: stripe_error.code
          }
        })
      end

      def stripe_payment_provider
        @stripe_payment_provider ||= payment_provider(customer)
      end

      def payment_status_succeeded?(payment_status)
        payment_status.to_sym == :succeeded
      end

      def reset_customer_dunning_campaign_status(payment_status)
        return unless payment_status_succeeded?(payment_status)
        return unless payable.try(:dunning_campaign)

        customer.reset_dunning_campaign_for_currency!(payable.currency)
      end
    end
  end
end
