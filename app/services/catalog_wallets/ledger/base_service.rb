# frozen_string_literal: true

module CatalogWallets
  module Ledger
    class BaseService < ::BaseService
      private

      # The lock is per customer, not per contract: one invoice can draw on the wallets of several contracts.
      def with_ledger_lock(wallet)
        Customers::LockService.call(customer_id: wallet.customer_id, scope: :catalog_wallet) do
          # Unlike FOR UPDATE, it lets rows that reference the wallet be inserted meanwhile.
          wallet.lock!("FOR NO KEY UPDATE")

          yield
        end
      end

      def move_balance(wallet, by:, webhook_subscription_cache: {})
        wallet.balance_cents += by
        wallet.save!
        CatalogWallets::Webhooks.enqueue_after_commit("contract_wallet.updated", wallet, webhook_subscription_cache:)

        # After commit, so the contract row stays out of the ledger lock order. The refresh runs the threshold check.
        after_commit do
          if wallet.organization.catalog_wallets_enabled? && wallet.contract.flag_wallets_for_refresh
            CatalogWallets::RefreshJob.perform_later(wallet.contract, wallet_ids: [wallet.id])
          end
        end
      end
    end
  end
end
