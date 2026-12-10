# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class DestroyService < BaseService
    Result = BaseResult[:credit_allocation]

    def initialize(credit_allocation:)
      @credit_allocation = credit_allocation
      super
    end

    def call
      return result.not_found_failure!(resource: "credit_allocation") unless credit_allocation

      ActiveRecord::Base.transaction do
        lock_wallet(wallet_of(credit_allocation))
        return result unless result.success?

        credit_allocation.lock!
        return result.not_found_failure!(resource: "credit_allocation") if credit_allocation.discarded?

        # Soft deleted: the grant entries of a contract credit allocation keep pointing at it,
        # their readers load it with_discarded.
        credit_allocation.discard!
        result.credit_allocation = credit_allocation
      end

      Utils::ActivityLog.produce_after_commit(credit_allocation, activity_type(credit_allocation, "deleted")) { result }
    end

    private

    attr_reader :credit_allocation
  end
end
