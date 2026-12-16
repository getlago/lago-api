# frozen_string_literal: true

module DailyUsages
  class ContractLockService < BaseLockService
    def initialize(contract:)
      @contract = contract
      super()
    end

    private

    attr_reader :contract

    def lock_owner
      Contract
    end

    def lock_key
      "contract-#{contract.id}-daily_usage"
    end
  end
end
