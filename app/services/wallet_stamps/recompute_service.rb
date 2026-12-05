# frozen_string_literal: true

module WalletStamps
  class RecomputeService < BaseService
    Result = BaseResult[:wallet_stamp]

    DEFAULT_DELAY_SECONDS = 120

    def initialize(customer:)
      @customer = customer
      super
    end

    def call
      return result unless flag_enabled?(customer.organization)

      Customers::LockService.call!(customer:, scope: :wallet_stamp) do
        next unless flag_enabled?(Organization.find(customer.organization_id))

        wallet_code = top_wallet_code
        effective_from = (Time.current + delay).change(usec: 0)

        latest = latest_stamp

        if latest.nil? || latest.effective_from <= effective_from
          result.wallet_stamp = append(wallet_code, effective_from) unless latest&.wallet_code == wallet_code
        else
          result.wallet_stamp = append(wallet_code, effective_from)

          pending_effective_froms(after: effective_from).each do |pending_effective_from|
            appended = append(wallet_code, pending_effective_from)
            result.wallet_stamp ||= appended
          end
        end
      end

      result
    end

    private

    attr_reader :customer

    def flag_enabled?(organization)
      organization.feature_flag_enabled?(:top_prio_wallet_stamping)
    end

    def append(wallet_code, effective_from)
      WalletStamps::AppendService.call!(customer:, wallet_code:, effective_from:).wallet_stamp
    end

    def delay
      seconds = Integer(ENV.fetch("LAGO_WALLET_STAMP_DELAY_SECONDS", DEFAULT_DELAY_SECONDS), exception: false)

      (seconds&.positive? ? seconds : DEFAULT_DELAY_SECONDS).seconds
    end

    def top_wallet_code
      wallets = customer.wallets.active.includes(:wallet_targets).in_application_order.reject(&:reserved_for_expiration_invoice?)

      wallets.find { it.code.present? && !it.limited_fee_types? && it.wallet_targets.empty? && it.ongoing_balance_cents.positive? }&.code
    end

    def latest_stamp
      WalletStamp
        .where(customer_id: customer.id)
        .order(effective_from: :desc, created_at: :desc, id: :desc)
        .select(:effective_from, :wallet_code)
        .first
    end

    def pending_effective_froms(after:)
      WalletStamp
        .where(customer_id: customer.id)
        .where("effective_from > ?", after)
        .distinct
        .order(:effective_from)
        .pluck(:effective_from)
    end
  end
end
