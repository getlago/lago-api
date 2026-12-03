# frozen_string_literal: true

module CatalogWallets
  module ContractWalletLock
    private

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
