# frozen_string_literal: true

module PaymentIntents
  # Serializes the payment link requests of one invoice, so that the link one of them replaces is
  # closed before another link is created.
  class LockService < BaseLockService
    def initialize(invoice:, timeout_seconds: ACQUIRE_LOCK_TIMEOUT)
      @invoice = invoice

      # A session lock: it is held across the provider calls without keeping a transaction open.
      super(timeout_seconds:, transaction: false)
    end

    private

    attr_reader :invoice

    def lock_owner
      PaymentIntent
    end

    def lock_key
      "payment-intents-invoice-#{invoice.id}"
    end
  end
end
