# frozen_string_literal: true

module Clock
  class GrantCreditAllocationsJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 30.minutes

    def perform
      due_catalog_wallet_ids.each { |catalog_wallet_id| CatalogWallets::SettleDueGrantsJob.perform_later(catalog_wallet_id) }
    end

    private

    def due_catalog_wallet_ids
      CatalogWalletCreditAllocation.due_for_grant(Time.current).without_paused_billing
        .joins(catalog_wallet: :customer).merge(CatalogWallet.kept)
        .where(customers: {deleted_at: nil})
        .distinct.order(:catalog_wallet_id).pluck(:catalog_wallet_id)
    end
  end
end
