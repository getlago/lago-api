# frozen_string_literal: true

module WalletStamps
  class AppendService < BaseService
    Result = BaseResult[:wallet_stamp]

    def initialize(customer:, wallet_code:, effective_from:, force: false)
      @customer = customer
      @wallet_code = wallet_code
      @effective_from = effective_from.floor(3)
      @force = force
      super
    end

    def call
      Customers::LockService.call!(customer:, scope: :wallet_stamp) do
        unless duplicate?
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

    attr_reader :customer, :wallet_code, :effective_from, :force

    # A forced append only repeats the code of a row that is still pending, so that a retried job adds nothing.
    def duplicate?
      valid_code, valid_from = WalletStamp
        .where(customer_id: customer.id, effective_from: ..effective_from)
        .order(effective_from: :desc, created_at: :desc, id: :desc)
        .pick(:wallet_code, :effective_from)

      return false unless wallet_code == valid_code

      !force || valid_from.present? && valid_from > Time.current
    end
  end
end
