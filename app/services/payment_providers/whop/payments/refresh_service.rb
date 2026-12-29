# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Payments
      # A charge Lago started, whose webhook never arrived or failed for good, is read from Whop once it has been
      # processing for a while. Only recent payments are refreshed.
      class RefreshService < BaseService
        Result = BaseResult[:payment]

        STALE_AFTER = 30.minutes
        RECOVERY_WINDOW = 1.month

        def self.recovery_range
          RECOVERY_WINDOW.ago..STALE_AFTER.ago
        end

        def self.candidates
          Payment
            .payment_type_provider
            .joins(:payment_provider)
            .where(payment_providers: {type: PaymentProviders::WhopProvider.to_s})
            .where(payable_payment_status: :processing)
            .where.not(provider_payment_id: nil)
            .where(updated_at: recovery_range)
        end

        def initialize(payment:)
          @payment = payment
          super
        end

        def call
          result.payment = payment
          return result unless payment.processing? && payment.payment_provider

          SyncService.call!(payment_provider: payment.payment_provider, whop_payment_id: payment.provider_payment_id)

          result.payment = payment.reload
          result
        end

        private

        attr_reader :payment
      end
    end
  end
end
