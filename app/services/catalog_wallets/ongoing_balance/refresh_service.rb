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
        return result unless contract.active? || contract.terminated?
        return result unless live_wallets.exists?

        inputs = BuildFeeInputsService.call(contract:, timestamp:)
        return result.fail_with_error!(inputs.error) if inputs.failure?

        estimate = EstimateService.call(contract:, fee_inputs: inputs.fee_inputs, timestamp:)
        return result.fail_with_error!(estimate.error) if estimate.failure?

        result.wallets = write(estimate.estimates)
        result
      end

      private

      attr_reader :contract, :timestamp

      def live_wallets
        CatalogWallet.where(organization_id: contract.organization_id, contract_id: contract.id).not_terminated
      end

      def write(estimates)
        synced_at = Time.current

        Customers::LockService.call(customer_id: contract.customer_id, scope: :catalog_wallet) do
          # The :catalog_wallet lock comes before the wallet rows, as the ledger takes them.
          wallets = live_wallets.where(id: estimates.keys).order(:id).lock("FOR NO KEY UPDATE").to_a

          changed = wallets.select do |wallet|
            wallet.update!(ongoing_balance_cents: wallet.balance_cents - estimates.fetch(wallet.id), last_ongoing_balance_sync_at: synced_at)
            wallet.saved_change_to_ongoing_balance_cents?
          end

          after_commit { changed.each { |wallet| CatalogWallets::ThresholdTopUpService.call(wallet:) } }

          wallets
        end.value
      end
    end
  end
end
