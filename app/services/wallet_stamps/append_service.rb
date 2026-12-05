# frozen_string_literal: true

module WalletStamps
  class AppendService < BaseService
    Result = BaseResult[:wallet_stamp]

    def initialize(customer:, wallet_code:, effective_from:)
      @customer = customer
      @wallet_code = wallet_code
      @effective_from = effective_from.floor(3)
      super
    end

    def call
      Customers::LockService.call!(customer:, scope: :wallet_stamp) do
        unless wallet_code == code_valid_at_effective_from
          result.wallet_stamp = WalletStamp.create!(
            organization: customer.organization,
            customer:,
            wallet_code:,
            effective_from:
          )
        end
      end

      result
    end

    private

    attr_reader :customer, :wallet_code, :effective_from

    def code_valid_at_effective_from
      WalletStamp
        .where(customer_id: customer.id, effective_from: ..effective_from)
        .order(effective_from: :desc, created_at: :desc, id: :desc)
        .pick(:wallet_code)
    end
  end
end
