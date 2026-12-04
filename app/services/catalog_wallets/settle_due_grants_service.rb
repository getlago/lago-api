# frozen_string_literal: true

module CatalogWallets
  class SettleDueGrantsService < BaseService
    Result = BaseResult[:wallet_transactions]

    def initialize(catalog_wallet:, timestamp: Time.current)
      @catalog_wallet = catalog_wallet
      @timestamp = timestamp
      super
    end

    def call
      wallet_transactions = []

      contract.with_lock("FOR SHARE", requires_new: true) do
        Customers::LockService.call(customer_id: catalog_wallet.customer_id, scope: :catalog_wallet) do
          catalog_wallet.lock!("FOR NO KEY UPDATE")

          due_credit_allocations.each do |credit_allocation|
            wallet_transactions.concat(settle_credit_allocation(credit_allocation))
          end
        end
      end

      result.wallet_transactions = wallet_transactions
      result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :catalog_wallet, :timestamp

    delegate :contract, :organization, to: :catalog_wallet

    def due_credit_allocations
      catalog_wallet.credit_allocations.billing_cycle.where(next_grant_at: ..timestamp).order(:next_grant_at, :id).to_a
    end

    def settle_credit_allocation(credit_allocation)
      granted = []
      after = nil

      loop do
        CatalogWalletCreditAllocations::RecomputeNextGrantAtService.call!(credit_allocation:, after:)
        cycle_started_at = credit_allocation.next_grant_at
        break if cycle_started_at.nil? || cycle_started_at > timestamp || ended_at_or_after?(cycle_started_at)

        if limit_reached?(credit_allocation)
          CatalogWalletCreditAllocations::RecomputeNextGrantAtService.call!(credit_allocation:, after: timestamp)
          break
        end

        unless credit_allocation.transactions.exists?(source_cycle_started_at: cycle_started_at)
          granted << grant(credit_allocation, cycle_started_at)
        end

        after = cycle_started_at
      end

      granted
    end

    def limit_reached?(credit_allocation)
      credit_allocation.billing_cycles.present? &&
        credit_allocation.transactions.counted_grants.count >= credit_allocation.billing_cycles
    end

    def ended_at_or_after?(time)
      contract.billing_ends_at.present? && time >= contract.billing_ends_at
    end

    def grant(credit_allocation, cycle_started_at)
      wallet_transaction = catalog_wallet.transactions.create!(
        organization:,
        direction: :inbound,
        status: :pending,
        reason: :credit_allocation,
        allocation_type: :billing_cycle,
        credit_allocation:,
        source_cycle_started_at: cycle_started_at,
        credit_amount_cents: credit_allocation.credit_amount_cents,
        purchase_amount_cents: 0,
        priority: credit_allocation.priority,
        remaining_credit_amount_cents: 0
      )

      CatalogWallets::Ledger::SettleService.call!(wallet_transaction:).wallet_transaction
    end
  end
end
