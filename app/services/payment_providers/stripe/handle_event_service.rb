# frozen_string_literal: true

module PaymentProviders
  module Stripe
    class HandleEventService < BaseService
      EVENT_MAPPING = {
        "setup_intent.succeeded" => PaymentProviders::Stripe::Webhooks::SetupIntentSucceededService,
        "payment_intent.succeeded" => PaymentProviders::Stripe::Webhooks::PaymentIntentSucceededService,
        "payment_intent.payment_failed" => PaymentProviders::Stripe::Webhooks::PaymentIntentPaymentFailedService,
        "customer.updated" => PaymentProviders::Stripe::Webhooks::CustomerUpdatedService,
        "charge.dispute.closed" => PaymentProviders::Stripe::Webhooks::ChargeDisputeClosedService,
        "payment_intent.canceled" => PaymentProviders::Stripe::Webhooks::PaymentIntentPaymentFailedService,
        "customer_cash_balance_transaction.created" =>
          PaymentProviders::Stripe::Webhooks::CustomerCashBalanceTransactionCreatedService
      }.freeze

      EXPECTED_EVENTS = (
        PaymentProviders::StripeProvider::WEBHOOKS_EVENTS + PaymentProviders::StripeProvider::INVOICE_WEBHOOKS_EVENTS
      ).freeze

      def initialize(organization:, event_json:)
        @organization = organization
        @event_json = event_json

        super
      end

      def call
        unless EXPECTED_EVENTS.include?(event.type)
          Rails.logger.warn("Unexpected stripe event type: #{event.type}")
          return result
        end

        if EVENT_MAPPING[event.type].present?
          EVENT_MAPPING[event.type].call(
            organization_id: organization.id,
            event:
          ).raise_if_error!

          return result
        end

        case event.type
        when "payment_method.detached"
          PaymentProviderCustomers::StripeService
            .call!(
              :delete_payment_method,
              organization_id: organization.id,
              stripe_customer_id: event.data.object.customer || event.data.previous_attributes.customer,
              payment_method_id: event.data.object.id,
              metadata: event.data.object.metadata.to_h.symbolize_keys
            )
        when "charge.refund.updated"
          CreditNotes::Refunds::StripeService
            .new.update_status(
              organization_id: organization.id,
              provider_refund_id: event.data.object.id,
              status: event.data.object.status,
              metadata: event.data.object.metadata.to_h.symbolize_keys
            )
        when *PaymentProviders::StripeProvider::INVOICE_WEBHOOKS_EVENTS
          # NOTE: the invoice events have no handler yet, and the job reads the result.
          result
        end
      rescue BaseService::NotFoundFailure => e
        # NOTE: Error with stripe sandbox should be ignord
        raise if event.livemode

        Rails.logger.warn("Stripe resource not found: #{e.message}. JSON: #{event_json}")
        BaseService::Result.new # NOTE: Prevents error from being re-raised
      end

      private

      attr_reader :organization, :body, :event_json

      def event
        @event ||= ::Stripe::Event.construct_from(JSON.parse(event_json))
      end
    end
  end
end
