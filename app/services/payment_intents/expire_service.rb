# frozen_string_literal: true

module PaymentIntents
  class ExpireService < BaseService
    Result = BaseResult[:payment_intents]

    # NOTE: without a payment intent, every link of the invoice that may still be open is closed.
    def initialize(invoice:, payment_intent: nil)
      @invoice = invoice
      @payment_intent = payment_intent
      super
    end

    def call
      payment_intents = PaymentIntent.where(invoice:)
      payment_intents = payment_intent ? payment_intents.where(id: payment_intent.id) : payment_intents.maybe_open_at_provider

      payment_intents.find_each do |intent|
        expire_provider_link(intent) if intent.provider_session_id.present?
        intent.expire_now! if intent.active?
      end

      result.payment_intents = payment_intents
      result
    end

    private

    attr_reader :invoice, :payment_intent

    def expire_provider_link(intent)
      # NOTE: the customer's provider was removed, or replaced by one that cannot expire links.
      #       The link is expired in Lago only: it stays payable at the provider until it expires
      #       there on its own, and a late payment can still reach the invoice through the provider webhook.
      if link_expiry_service
        link_expiry_service.call!(:expire_payment_url, invoice, intent)
      else
        Rails.logger.warn(
          "PaymentIntents::ExpireService: provider cannot expire payment link, " \
          "expired in Lago only for invoice #{invoice.id} payment_intent #{intent.id}"
        )
      end
    end

    def link_expiry_service
      return @link_expiry_service if defined?(@link_expiry_service)

      provider = invoice.customer.payment_provider
      return @link_expiry_service = nil if provider.blank?

      klass = Invoices::Payments::PaymentProviders::Factory.service_class(provider)
      @link_expiry_service = (klass if klass.declares?(:expire_payment_url))
    end
  end
end
