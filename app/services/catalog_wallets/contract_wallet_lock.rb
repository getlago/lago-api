# frozen_string_literal: true

module CatalogWallets
  module ContractWalletLock
    private

    # Templates lock the plan wallet, so a copy sees one version of them
    def lock_catalog_wallet(wallet, terminated_code:)
      if wallet.is_a?(PlanWallet)
        wallet.lock!
        result.not_found_failure!(resource: "plan_wallet") if wallet.discarded?
      else
        lock_contract_wallet(wallet, terminated_code:)
      end
    end

    # Contract wallets share the contract lock with its end and plan change, then lock the wallet in the mode of
    # UsageMonitoring::CatalogWalletAlerts::BaselineService, which an alert create raises it to.
    def lock_contract_wallet(wallet, terminated_code:)
      wallet.contract.lock!("FOR SHARE")
      wallet.lock!("FOR NO KEY UPDATE")

      if wallet.discarded?
        result.not_found_failure!(resource: "contract_wallet")
      elsif Contract::LIVE_STATUSES.exclude?(wallet.contract.status)
        result.forbidden_failure!(code: "contract_not_live")
      elsif wallet.terminated_at?
        result.forbidden_failure!(code: terminated_code)
      end
    end
  end
end
