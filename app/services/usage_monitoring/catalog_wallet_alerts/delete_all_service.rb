# frozen_string_literal: true

module UsageMonitoring
  module CatalogWalletAlerts
    # Deletes the alerts of the given wallets for good, inside the caller's transaction and locks. Their thresholds go
    # with them (ON DELETE CASCADE), and their history stays, since it keeps a copy of each alert's code, name and type.
    class DeleteAllService < BaseService
      Result = BaseResult

      # One wallet, a list or a relation of contract wallets or of plan wallet templates
      def initialize(catalog_wallets: nil, plan_wallets: nil)
        @catalog_wallets = catalog_wallets
        @plan_wallets = plan_wallets
        super
      end

      def call
        delete_contract_wallet_alerts unless catalog_wallets.nil?
        PlanWalletAlert.where(plan_wallet: plan_wallets).delete_all unless plan_wallets.nil?
        result
      end

      private

      attr_reader :catalog_wallets, :plan_wallets

      # Locked in id order first, as a baseline locks the alerts it starts: deleted in scan order, they could deadlock
      def delete_contract_wallet_alerts
        ids = CatalogWalletAlert.where(catalog_wallet: catalog_wallets).order(:id).lock.ids
        CatalogWalletAlert.where(id: ids).delete_all
      end
    end
  end
end
