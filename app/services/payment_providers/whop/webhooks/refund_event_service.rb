# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Webhooks
      class RefundEventService < BaseService
        Result = BaseResult

        def initialize(payment_provider:, event:)
          @payment_provider = payment_provider
          @event = event

          super
        end

        # Read from the API, as refund events can arrive out of order: only refunds this connection asked for are
        # applied.
        def call
          whop_refund = PaymentProviders::Whop::Client.new(payment_provider).retrieve_refund(event.dig("data", "id"))
          return result unless whop_refund.dig("metadata", "lago_payment_provider_id") == payment_provider.id

          CreditNotes::Refunds::WhopService.new.update_status(payment_provider:, whop_refund:).raise_if_error!
          result
        end

        private

        attr_reader :payment_provider, :event
      end
    end
  end
end
