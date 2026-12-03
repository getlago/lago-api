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

      def move_balance(wallet, by:)
        wallet.balance_cents += by
        wallet.save!
        start_alerts(wallet) if by.positive?

        after_commit { CatalogWallets::ThresholdTopUpService.call(wallet:) }
        UsageMonitoring::DispatchCatalogWalletAlertsService.call!(catalog_wallet: wallet)
      end

      # Right after the credit, so a debit later in the same transaction is evaluated from the baseline, not taken into
      # it. Activation locks the contract before the wallet, so it is read unlocked, fresh since the wallet was reloaded
      def start_alerts(wallet)
        return unless wallet.contract.active?

        UsageMonitoring::CatalogWalletAlerts::BaselineService.call!(catalog_wallet: wallet)
      end
    end
  end
end
