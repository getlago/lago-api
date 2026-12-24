# frozen_string_literal: true

module PaymentIntents
  # Call it in the transaction that changes the amount due, so the next payment URL has the new amount.
  # The provider's page of the old link is closed by a job after the commit.
  class InvalidateService < BaseService
    Result = BaseResult[:payment_intent]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      payment_intent = PaymentIntent.active.find_by(invoice:)
      return result unless payment_intent

      payment_intent.expire_now!
      PaymentIntents::ExpireJob.perform_after_commit(invoice, payment_intent)

      result.payment_intent = payment_intent
      result
    end

    private

    attr_reader :invoice
  end
end
