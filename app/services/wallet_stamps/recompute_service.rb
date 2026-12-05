# frozen_string_literal: true

module WalletStamps
  class RecomputeService < BaseService
    Result = BaseResult[:wallet_stamp]

    def initialize(customer:)
      @customer = customer
      super
    end

    def call
      return result unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

      Customers::LockService.call!(customer:, scope: :wallet_stamp) do
        effective_from = (Time.current + delay).change(usec: 0)
        wallet_code = top_wallet_code

        unless wallet_code == code_valid_at(effective_from)
          result.wallet_stamp = WalletStamp.create!(
            organization_id: customer.organization_id,
            customer_id: customer.id,
            wallet_code:,
            effective_from:
          )
        end
      end

      result
    end

    private

    attr_reader :customer

    def delay
      ENV.fetch("LAGO_WALLET_STAMP_DELAY_SECONDS", 120).to_i.seconds
    end

    def top_wallet_code
      wallets = customer.wallets.active.includes(:wallet_targets).in_application_order.reject(&:reserved_for_expiration_invoice?)

      wallets.find { it.code.present? && !it.limited_fee_types? && it.wallet_targets.empty? && it.ongoing_balance_cents.positive? }&.code
    end

    def code_valid_at(effective_from)
      WalletStamp
        .where(customer_id: customer.id, effective_from: ..effective_from)
        .order(effective_from: :desc, created_at: :desc, id: :desc)
        .pick(:wallet_code)
    end
  end
end
