# frozen_string_literal: true

module WalletStamps
  class AppendService < BaseService
    Result = BaseResult[:wallet_stamp]

    def initialize(customer:, wallet_code:, effective_from:, force: false, flipped_at: nil)
      @customer = customer
      @wallet_code = wallet_code
      @effective_from = effective_from.floor(3)
      @force = force
      @flipped_at = flipped_at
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

    attr_reader :customer, :wallet_code, :effective_from, :force, :flipped_at

    # A forced append repeats the code of an older row. It only counts a same-code row as a duplicate when
    # it was created at or after flipped_at (the flag-on flip), or, without a flip time, while it is still pending,
    # so that a retried or re-run job adds nothing.
    def duplicate?
      valid_code, valid_from, valid_created_at = WalletStamp
        .where(customer_id: customer.id, effective_from: ..effective_from)
        .order(effective_from: :desc, created_at: :desc, id: :desc)
        .pick(:wallet_code, :effective_from, :created_at)

      return false unless wallet_code == valid_code

      return true unless force
      return valid_created_at >= flipped_at if flipped_at

      valid_from > Time.current
    end
  end
end
