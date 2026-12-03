# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class DestroyService < BaseService
    Result = BaseResult[:credit_allocation]

    activity_loggable(
      action: "contract_wallet_credit_allocation.deleted",
      record: -> { credit_allocation }
    )

    def initialize(credit_allocation:)
      @credit_allocation = credit_allocation
      super
    end

    def call
      return result.not_found_failure!(resource: "credit_allocation") unless credit_allocation

      ActiveRecord::Base.transaction do
        lock_wallet(credit_allocation.catalog_wallet)
        return result unless result.success?

        credit_allocation.lock!
        return result.not_found_failure!(resource: "credit_allocation") if credit_allocation.discarded?

        # Its grant entries keep pointing at it: their readers load the credit allocation with_discarded.
        credit_allocation.discard!
        result.credit_allocation = credit_allocation
      end

      result
    end

    private

    attr_reader :credit_allocation
  end
end
