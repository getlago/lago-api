# frozen_string_literal: true

module Contracts
  # Moves the start of a pending contract that was due while its organization was deactivated, so its activation bills
  # from the reactivation. Its billing days stay those of the planned start.
  class PostponeStartService < BaseService
    Result = BaseResult[:contract]

    def initialize(contract:, started_at:)
      @contract = contract
      @started_at = started_at
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      ActiveRecord::Base.transaction do
        Customers::LockService.call!(customer: contract.customer, scope: :billing_schedule) do
          contract.lock!
          # Read again under the lock: a contract canceled or already moved is left alone.
          if contract.pending? && contract.started_at < started_at
            contract.update!(billing_anchor_date: contract.effective_billing_anchor_date, started_at:)
          end
        end
      end

      result.contract = contract
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :contract, :started_at
  end
end
