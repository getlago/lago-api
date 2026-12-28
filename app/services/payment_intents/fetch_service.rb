# frozen_string_literal: true

module PaymentIntents
  class FetchService < BaseService
    Result = BaseResult[:payment_intent]

    # success_redirect_url: nil sends the payer to the URL of the payment provider.
    def initialize(invoice:, success_redirect_url: nil)
      @invoice = invoice
      @success_redirect_url = success_redirect_url
      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice

      PaymentIntent.awaiting_expiration.find_by(invoice:)&.expired!
      expire_link_to_another_url
      payment_intent = PaymentIntent.non_expired.find_or_create_by!(invoice:, organization: invoice.organization) do |new_intent|
        new_intent.success_redirect_url = success_redirect_url
      end

      # A concurrent request created the active intent first, for another URL.
      if payment_intent.success_redirect_url != success_redirect_url
        return result.lock_acquisition_failure!(message: "payment link requested for another success URL")
      end

      if payment_intent.payment_url.blank?
        payment_url_result = Invoices::Payments::PaymentProviders::Factory
          .for(invoice)
          .call!(:generate_payment_url, invoice, payment_intent)

        if payment_url_result.payment_url.blank?
          return result.single_validation_failure!(error_code: "payment_provider_error")
        end

        # Only Stripe returns a checkout session, which expire_payment_url closes later.
        payment_intent.update!(
          payment_url: payment_url_result.payment_url,
          provider_session_id: payment_url_result.try(:provider_session_id)
        )
      end

      result.payment_intent = payment_intent
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    # A concurrent request created the active intent first. Retried, the request uses it.
    rescue ActiveRecord::RecordNotUnique => e
      raise unless violated_unique_index(e) == "index_payment_intents_on_invoice_id_and_status"

      result.lock_acquisition_failure!(message: e.message, error: e)
    # Closing the replaced session failed. The intent stays active, so that no second session is payable.
    rescue ::Stripe::AuthenticationError, ::Stripe::PermissionError => e
      result.third_party_failure!(third_party: "Stripe", error_code: e.code, error_message: e.message)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :invoice, :success_redirect_url

    def expire_link_to_another_url
      active_intent = PaymentIntent.active.find_by(invoice:)
      return if active_intent.nil? || active_intent.success_redirect_url == success_redirect_url

      PaymentIntents::ExpireService.call!(invoice:)
    end
  end
end
