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

      PaymentIntents::LockService.call(invoice:) { fetch_payment_intent }
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    # A concurrent request created the active intent first. Retried, the request uses it.
    rescue ActiveRecord::RecordNotUnique => e
      raise unless violated_unique_index(e) == "index_payment_intents_on_invoice_id_and_status"

      result.lock_acquisition_failure!(message: e.message, error: e)
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :invoice, :success_redirect_url

    def fetch_payment_intent
      PaymentIntent.awaiting_expiration.find_by(invoice:)&.expired!

      payment_intent = reusable_payment_intent ||
        PaymentIntent.create!(invoice:, organization: invoice.organization, success_redirect_url:)

      if payment_intent.payment_url.blank?
        amount_cents = invoice.total_due_amount_cents
        payment_url_result = Invoices::Payments::PaymentProviders::Factory
          .for(invoice)
          .call!(:generate_payment_url, invoice, payment_intent)

        if payment_url_result.payment_url.blank?
          return result.single_validation_failure!(error_code: "payment_provider_error")
        end

        unless save_link(payment_intent, payment_url_result, amount_cents)
          return result.lock_acquisition_failure!(message: "the invoice changed while its payment URL was created")
        end
      end

      result.payment_intent = payment_intent
    end

    # The active intent, unless it returns to another URL and its link can no longer be paid. A link
    # that a payer has completed, or that the customer's current Stripe account cannot close, is
    # returned as it is, so that the invoice never has two payable links.
    def reusable_payment_intent
      payment_intent = PaymentIntent.non_expired.find_by(invoice:)
      return payment_intent if payment_intent.nil? || payment_intent.success_redirect_url == success_redirect_url
      return payment_intent unless link_closed?(payment_intent)

      payment_intent.expire_now!
      nil
    end

    def link_closed?(payment_intent)
      return true if payment_intent.payment_url.blank?
      return false if payment_intent.provider_session_id.blank? || invoice.customer.payment_provider&.to_s != "stripe"

      Invoices::Payments::StripeService.call!(:close_payment_url, invoice, payment_intent).closed
    end

    # The invoice can be paid, credited or voided until the provider answers. A change that finds the intent
    # expires it, the amount shows a change made before the intent existed.
    def save_link(payment_intent, link, amount_cents)
      payment_intent.with_lock do
        # Only Stripe and Whop return a session id, which closes the link later.
        payment_intent.update!(payment_url: link.payment_url, provider_session_id: link.try(:provider_session_id))
        invoice.reload
        next true if payment_intent.active? && !invoice.payment_succeeded? && invoice.total_due_amount_cents == amount_cents

        payment_intent.expire_now!
        PaymentIntents::ExpireJob.perform_after_commit(invoice, payment_intent)
        false
      end
    end
  end
end
