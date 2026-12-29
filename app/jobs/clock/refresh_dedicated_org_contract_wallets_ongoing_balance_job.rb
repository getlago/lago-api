# frozen_string_literal: true

module Clock
  class RefreshDedicatedOrgContractWalletsOngoingBalanceJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      return unless License.premium?

      Contract
        .where(organization_id: Utils::DedicatedWorkerConfig.organization_ids)
        .without_paused_billing
        .due_for_wallet_refresh
        .find_each do |contract|
          CatalogWallets::RefreshJob.perform_later(contract)
        end
    end
  end
end
