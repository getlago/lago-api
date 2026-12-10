# frozen_string_literal: true

module WalletStamps
  class StopService < BaseService
    Result = BaseResult

    def initialize(customer:, effective_from: nil)
      @customer = customer
      @effective_from = (effective_from || Time.current).floor(3)
      super
    end

    def call
      Customers::LockService.call!(customer:, scope: :wallet_stamp) do
        append(effective_from)
        overridable_effective_froms.each { append(it) }
      end

      result
    end

    private

    attr_reader :customer, :effective_from

    def append(at)
      WalletStamps::AppendService.call!(customer:, wallet_code: nil, effective_from: at)
    end

    # Rows written before the flip and still pending at it. A row created after the flip comes from a
    # later re-enable and must survive, also at an effective_from an older row shares.
    def overridable_effective_froms
      rows = WalletStamp.where(customer_id: customer.id).where("effective_from > ?", effective_from)
      newer = rows.where("created_at >= ?", effective_from).distinct.pluck(:effective_from)

      rows.where("created_at < ?", effective_from).distinct.order(:effective_from).pluck(:effective_from) - newer
    end
  end
end
