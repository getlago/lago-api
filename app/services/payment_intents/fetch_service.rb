# frozen_string_literal: true

module PaymentIntents
  class FetchService < BaseService
    Result = BaseResult[:payment_intent]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice

      outdated_intent = PaymentIntent.awaiting_expiration.find_by(invoice:)
      with_short_lock_wait { outdated_intent.expired! } if outdated_intent
      payment_intent = PaymentIntent.non_expired.find_or_create_by!(invoice:, organization: invoice.organization)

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
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    # A concurrent request created the active intent first. Retried, the request uses it.
    rescue ActiveRecord::RecordNotUnique => e
      raise unless violated_unique_index(e) == "index_payment_intents_on_invoice_id_and_status"

      result.lock_acquisition_failure!(message: e.message, error: e)
    rescue ActiveRecord::LockWaitTimeout => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :invoice

    # The invoice can be paid, credited or voided until the provider answers. Its lock waits for a change
    # not committed yet: an offset only references the invoice, and that also conflicts with FOR UPDATE.
    def save_link(payment_intent, link, amount_cents)
      with_short_lock_wait do
        invoice.lock!
        payment_intent.lock!
        # A link saved by a concurrent request had the right amount, and any change since then expired it.
        right_amount = payment_intent.payment_url.present? || invoice.total_due_amount_cents == amount_cents
        record_link(payment_intent, link)
        next true if payment_intent.active? && payable? && right_amount

        expire_and_close(payment_intent)
        false
      end
    rescue ActiveRecord::LockWaitTimeout
      expire_unchecked_link(payment_intent, link)
      false
    end

    # A concurrent request may have returned its link already, so that one is kept and this one closed.
    def record_link(payment_intent, link)
      # Only Stripe and Whop return a session id, which expire_payment_url closes later.
      session_id = link.try(:provider_session_id)
      attributes = {payment_url: link.payment_url, provider_session_id: session_id}

      if payment_intent.payment_url.blank?
        payment_intent.update!(attributes)
      elsif session_id && session_id != payment_intent.provider_session_id
        expire_and_close(PaymentIntent.new(invoice:, organization: invoice.organization, **attributes))
      end
    end

    def expire_unchecked_link(payment_intent, link)
      with_short_lock_wait do
        payment_intent.lock!
        saved_by_concurrent_request = payment_intent.payment_url.present?
        record_link(payment_intent, link)
        expire_and_close(payment_intent) unless saved_by_concurrent_request
      end
    end

    def expire_and_close(payment_intent)
      payment_intent.expire_now!
      PaymentIntents::ExpireJob.perform_after_commit(invoice, payment_intent)
    end

    def payable?
      invoice.allow_manual_payment? && !invoice.payment_succeeded?
    end

    # A billing transaction can hold the invoice for longer than an API request should wait.
    def with_short_lock_wait
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '3s'")
        yield
      end
    end
  end
end
