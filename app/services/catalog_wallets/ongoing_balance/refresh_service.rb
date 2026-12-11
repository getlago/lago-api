# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    # Writes each live wallet's balance less what billing will take from it. The usage and drafts are
    # priced before the lock, so a slow provider call never holds it.
    class RefreshService < BaseService
      Result = BaseResult[:wallets]

      def initialize(contract:, timestamp: Time.current)
        @contract = contract
        @timestamp = timestamp
        super
      end

      def call
        result.wallets = []
        return clear_flag unless Contract::WALLET_REFRESH_STATUSES.include?(contract.status)
        return clear_flag unless live_wallets.exists?

        balances = live_wallets.pluck(:id, :balance_cents).to_h
        inputs = BuildFeeInputsService.call(contract:, timestamp:)
        return result.fail_with_error!(inputs.error) if inputs.failure?

        estimate = EstimateService.call(contract:, fee_inputs: inputs.fee_inputs, timestamp:)
        return result.fail_with_error!(estimate.error) if estimate.failure?

        wallets = write(estimate.estimates, balances)
        return result if wallets.nil?

        result.wallets = wallets
        clear_flag
      end

      private

      attr_reader :contract, :timestamp

      def live_wallets
        CatalogWallet.where(organization_id: contract.organization_id, contract_id: contract.id).not_terminated
      end

      def write(estimates, balances)
        synced_at = Time.current

        Customers::LockService.call(customer_id: contract.customer_id, scope: :catalog_wallet) do
          # The :catalog_wallet lock comes before the wallet rows, as the ledger takes them.
          wallets = live_wallets.where(id: estimates.keys).order(:id).lock("FOR NO KEY UPDATE").to_a
          # A ledger move during the estimate may be missing from it or counted twice (a debited draft),
          # and moves every wallet's share, so the refresh it triggers writes them instead.
          next if wallets.any? { |wallet| wallet.balance_cents != balances[wallet.id] }

          changed = wallets.select do |wallet|
            # Compared with the value served so far: a wallet never refreshed serves its balance, not the column's 0.
            previous = wallet.current_ongoing_balance_cents
            wallet.update!(ongoing_balance_cents: wallet.balance_cents - estimates.fetch(wallet.id), last_ongoing_balance_sync_at: synced_at)
            wallet.ongoing_balance_cents != previous
          end

          after_commit { changed.each { |wallet| CatalogWallets::ThresholdTopUpService.call(wallet:) } }

          wallets
        end.value
      end

      # As v1, cleared only once the balances are written, so a failed run stays flagged and a change
      # landing during the run waits for the next flag. Outside the lock, which comes after the contract row.
      def clear_flag
        contract.update_awaiting_wallet_refresh!(false)
        result
      end
    end
  end
end
