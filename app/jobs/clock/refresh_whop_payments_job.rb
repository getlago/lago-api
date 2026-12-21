# frozen_string_literal: true

module Clock
  class RefreshWhopPaymentsJob < ClockJob
    unique :until_executed, on_conflict: :log

    BATCH_SIZE = 100
    SPACING = 1.minute

    def perform
      PaymentProviders::Whop::Payments::RefreshService.candidates.find_in_batches(batch_size: BATCH_SIZE).with_index do |payments, index|
        payments.each do |payment|
          PaymentProviders::Whop::RefreshPaymentJob.set(wait: index * SPACING).perform_later(payment)
        end
      end
    end
  end
end
