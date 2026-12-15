# frozen_string_literal: true

module Customers
  class UpdateTopWalletCodeService < BaseService
    Result = BaseResult

    def initialize(customer:)
      @customer = customer
      super
    end

    def call
      return result unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

      # The customer may have been loaded before another refresh changed the code, so the database value is compared.
      wallet_code = top_wallet_code
      Customer.with_discarded
        .where(id: customer.id)
        .where("top_wallet_code IS DISTINCT FROM ?", wallet_code)
        .update_all(top_wallet_code: wallet_code, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      result
    end

    private

    attr_reader :customer

    def top_wallet_code
      customer.wallets.active.includes(:wallet_targets).in_application_order.find { stampable?(it) }&.code
    end

    # A targeted fee is paid by its wallet whatever the wallet is limited to, so a limited wallet is never stamped.
    def stampable?(wallet)
      wallet.code.present? &&
        !wallet.expired? &&
        wallet.ongoing_balance_cents.positive? &&
        !wallet.limited_fee_types? &&
        wallet.wallet_targets.empty?
    end
  end
end
