# frozen_string_literal: true

module WalletStamps
  class StopService < BaseService
    Result = BaseResult

    def initialize(customer:)
      @customer = customer
      super
    end

    def call
      return result if flag_enabled?

      Customers::LockService.call!(customer:, scope: :wallet_stamp) do
        next if flag_enabled?

        effective_from = Time.current.change(usec: 0)

        append(effective_from)
        pending_effective_froms(after: effective_from).each { append(it) }
      end

      result
    end

    private

    attr_reader :customer

    def flag_enabled?
      Organization.find(customer.organization_id).feature_flag_enabled?(:top_prio_wallet_stamping)
    end

    def append(effective_from)
      WalletStamps::AppendService.call!(customer:, wallet_code: nil, effective_from:)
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
