# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    class RefreshService < BaseService
      Result = BaseResult[:wallets]

      def initialize(contract:, timestamp: Time.current)
        @contract = contract
        @timestamp = timestamp
        super
      end

      def call
        result.wallets = []
        return result unless Contract::WALLET_REFRESH_STATUSES.include?(contract.status)
        return result unless live_wallets.exists?

        wallets_read = wallets_state
        inputs = BuildFeeInputsService.call(contract:, timestamp:)
        return result.fail_with_error!(inputs.error) if inputs.failure?

        estimate = EstimateService.call(contract:, fee_inputs: inputs.fee_inputs, timestamp:)
        return result.fail_with_error!(estimate.error) if estimate.failure?

        result.wallets = write(estimate.estimates, wallets_read)
        result
      end

      private

      attr_reader :contract, :timestamp

      def live_wallets
        CatalogWallet.where(organization_id: contract.organization_id, contract_id: contract.id).not_terminated
      end

      def wallets_state
        wallets = live_wallets.order(:id).pluck(:id, :balance_cents, :priority)
        selectors = CatalogWalletSelector.where(catalog_wallet_id: wallets.map(&:first))

        [wallets, selectors.order(:id).pluck(:id, :with_product_filters)]
      end

      def write(estimates, wallets_read)
        Customers::LockService.call(customer_id: contract.customer_id, scope: :catalog_wallet) do
          # The :catalog_wallet lock comes before the wallet rows, as the ledger takes them.
          wallets = live_wallets.order(:id).lock("FOR NO KEY UPDATE").to_a
          # A ledger move or an edit during the estimate may be missing from it or counted twice (a debited draft),
          # and moves every wallet's share, so the refresh it triggers writes them instead.
          next [] if wallets_state != wallets_read
          # A refresh that started later has already written, from newer usage.
          next [] if wallets.any? { |wallet| wallet.last_ongoing_balance_sync_at&.after?(timestamp) }

          changed = wallets.select do |wallet|
            previous = wallet.current_ongoing_balance_cents
            wallet.update!(ongoing_balance_cents: wallet.balance_cents - estimates.fetch(wallet.id), last_ongoing_balance_sync_at: timestamp)
            wallet.ongoing_balance_cents != previous
          end

          after_commit { changed.each { |wallet| CatalogWallets::ThresholdTopUpService.call(wallet:) } }

          wallets
        end.value
      end
    end
  end
end
