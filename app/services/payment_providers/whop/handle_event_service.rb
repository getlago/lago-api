# frozen_string_literal: true

module PaymentProviders
  module Whop
    class HandleEventService < BaseService
      Result = BaseResult

      HANDLERS = {
        "setup_intent.succeeded" => PaymentProviders::Whop::Webhooks::SetupIntentSucceededService,
        "payment.succeeded" => PaymentProviders::Whop::Webhooks::PaymentEventService,
        "payment.failed" => PaymentProviders::Whop::Webhooks::PaymentEventService,
        "payment.pending" => PaymentProviders::Whop::Webhooks::PaymentEventService,
        "payment.canceled" => PaymentProviders::Whop::Webhooks::PaymentEventService,
        "payment.requires_action" => PaymentProviders::Whop::Webhooks::PaymentEventService,
        "refund.created" => PaymentProviders::Whop::Webhooks::RefundEventService,
        "refund.updated" => PaymentProviders::Whop::Webhooks::RefundEventService,
        "dispute.created" => PaymentProviders::Whop::Webhooks::DisputeEventService,
        "dispute.updated" => PaymentProviders::Whop::Webhooks::DisputeEventService,
        "dispute_alert.created" => PaymentProviders::Whop::Webhooks::DisputeEventService
      }.freeze

      def initialize(payment_provider:, event_json:)
        @payment_provider = payment_provider
        @event_json = event_json

        super
      end

      def call
        HANDLERS[event["type"]]&.call!(payment_provider:, event:)

        result
      end

      private

      attr_reader :payment_provider, :event_json

      def event
        @event ||= JSON.parse(event_json)
      end
    end
  end
end
