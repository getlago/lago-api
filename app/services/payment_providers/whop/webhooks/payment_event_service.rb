# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Webhooks
      class PaymentEventService < BaseService
        Result = BaseResult

        def initialize(payment_provider:, event:)
          @payment_provider = payment_provider
          @event = event

          super
        end

        # The webhook covers every payment of the Whop account; only those Lago started carry its metadata.
        def call
          data = event["data"] || {}
          return result unless PaymentProviders::Whop::Payments::SyncService.lago_payment?(data["metadata"], payment_provider.organization_id)

          PaymentProviders::Whop::Payments::SyncService.call!(payment_provider:, whop_payment_id: data["id"], event_type: event["type"])

          result
        end

        private

        attr_reader :payment_provider, :event
      end
    end
  end
end
