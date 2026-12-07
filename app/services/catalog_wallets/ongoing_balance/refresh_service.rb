# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    # Writes each live wallet's balance less what billing will take from it. The usage and drafts are
    # priced before the lock, so a slow provider call never holds it.
    class RefreshService < BaseService
      Result = BaseResult[:wallets]

      def initialize(contract:, timestamp: Time.current, raise_transient_provider_errors: false)
        @contract = contract
        @timestamp = timestamp
        @raise_transient_provider_errors = raise_transient_provider_errors
        super
      end

      def call
        result.wallets = []
        return result unless Contract::WALLET_REFRESH_STATUSES.include?(contract.status)
        return result unless live_wallets.exists?

        inputs = BuildFeeInputsService.call(contract:, timestamp:, raise_transient_provider_errors:)
        return result.fail_with_error!(inputs.error) if inputs.failure?

        estimate = EstimateService.call(contract:, fee_inputs: inputs.fee_inputs, timestamp:, raise_transient_provider_errors:)
        return result.fail_with_error!(estimate.error) if estimate.failure?

        result.wallets = write(estimate.estimates)
        result
      end

      private

      attr_reader :contract, :timestamp, :raise_transient_provider_errors

      def live_wallets
        CatalogWallet.where(organization_id: contract.organization_id, contract_id: contract.id).not_terminated
      end

      def write(estimates)
        Customers::LockService.call(customer_id: contract.customer_id, scope: :catalog_wallet) do
          # The :catalog_wallet lock comes before the wallet rows, as the ledger takes them.
          wallets = live_wallets.where(id: estimates.keys).order(:id).lock("FOR NO KEY UPDATE").to_a

          changed_ids = wallets.filter_map do |wallet|
            wallet.update!(ongoing_balance_cents: wallet.balance_cents - estimates.fetch(wallet.id))
            wallet.id if wallet.saved_change_to_ongoing_balance_cents?
          end

          synced = live_wallets.where(id: wallets.map(&:id))
          synced.touch_all(:last_ongoing_balance_sync_at) # rubocop:disable Rails/SkipsModelValidations
          fresh = synced.order(:id).to_a

          after_commit do
            fresh.each { |wallet| CatalogWallets::ThresholdTopUpService.call(wallet:) if changed_ids.include?(wallet.id) }
          end

          fresh
        end.value
      end
    end
  end
end
