# frozen_string_literal: true

module Contracts
  # Ends a live contract's lifecycle. An active contract that already ran is
  # terminated; a draft or pending one that never started is canceled instead — two
  # names for the same "no longer live" outcome, so history keeps whether the
  # agreement ever took effect. Both transitions are terminal: a terminated or
  # canceled contract is history and cannot be terminated again.
  #
  # Terminating keeps billing cursors alive until all coverage through the end is processed.
  class TerminateService < BaseService
    Result = BaseResult[:contract]

    def initialize(contract:, timestamp: Time.current)
      @contract = contract
      @timestamp = timestamp
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      # The clock's lock first, then the row: writing billing output takes a key-share lock on the
      # contract row, so the reverse order deadlocks with a running clock.
      Customers::LockService.call(customer: contract.customer, scope: :billing_schedule) do
        # Re-read under lock: a pending contract the clock just activated has
        # taken effect, so it is terminated rather than canceled.
        contract.with_lock(requires_new: true) do
          unless Contract::LIVE_STATUSES.include?(contract.status)
            return result.single_validation_failure!(field: :contract, error_code: "cannot_terminate")
          end

          event_type = contract.active? ? "contract.terminated" : "contract.canceled"
          if contract.active?
            terminate
          else
            contract.update!(status: :canceled, canceled_at: timestamp)
          end
          delete_wallet_alerts

          SendWebhookJob.perform_after_commit(event_type, contract)
          Utils::ActivityLog.produce_after_commit(contract, event_type)
        end
      end

      result.contract = contract
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :contract, :timestamp

    def terminate
      contract.update!(status: :terminated, terminated_at: timestamp)

      termination_result = BillingOperations::TerminateService.call!(
        contract:, timestamp: contract.terminated_at
      )
      if termination_result.billing_operations.any? { it.due_for_processing?(timestamp: Time.current) }
        BillingOperations::ProcessJob.perform_after_commit(contract.customer_id)
      end
      # Nothing left to bill reads the snapshots; otherwise the last close deletes them
      RecurringAggregationSnapshots::DeleteTerminatedContractService.call!(contract:)
      recompute_credit_allocations if contract.organization.catalog_wallets_enabled?
    end

    def recompute_credit_allocations
      contract.billing_cycle_credit_allocations.where.not(next_grant_at: nil).find_each do |credit_allocation|
        CatalogWalletCreditAllocations::RecomputeNextGrantAtService.call!(credit_allocation:)
      end
    end

    # A contract wallet's alerts end with the contract
    def delete_wallet_alerts
      UsageMonitoring::CatalogWalletAlerts::DeleteAllService.call!(catalog_wallets: contract.wallets)
    end
  end
end
