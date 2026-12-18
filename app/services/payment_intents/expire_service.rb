# frozen_string_literal: true

module PaymentIntents
  class ExpireService < BaseService
    Result = BaseResult[:payment_intents]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      payment_intents = PaymentIntent.active.where(invoice:)

      payment_intents.find_each do |payment_intent|
        if payment_intent.provider_session_id.present?
          expire_provider_link(payment_intent)
        end

        # NOTE: also move expires_at into the past so the intent leaves the reuse window
        #       (PaymentIntent.non_expired is time-based) and a fresh intent is generated next time.
        payment_intent.update!(status: :expired, expires_at: Time.current)
      end

      result.payment_intents = payment_intents
      result
    end

    private

    attr_reader :invoice

    def expire_provider_link(payment_intent)
      # NOTE: the customer's provider was removed, or replaced by one that cannot expire links.
      #       The link is expired in Lago only: it stays payable at the provider until it expires
      #       there on its own, and a late payment can still reach the invoice through the provider webhook.
      if link_expiry_service
        link_expiry_service.call!(:expire_payment_url, invoice, payment_intent)
      else
        Rails.logger.warn(
          "PaymentIntents::ExpireService: provider cannot expire payment link, " \
          "expired in Lago only for invoice #{invoice.id} payment_intent #{payment_intent.id}"
        )
      end
    end

    def link_expiry_service
      return @link_expiry_service if defined?(@link_expiry_service)

      provider = invoice.customer&.payment_provider
      return @link_expiry_service = nil if provider.blank?

      klass = Invoices::Payments::PaymentProviders::Factory.service_class(provider)
      @link_expiry_service = (klass if klass.declares?(:expire_payment_url))
    end
  end
end
