# frozen_string_literal: true

module V2
  module WalletTaxes
    # Keep the latest linked tax first, including when webhooks preload a batch of wallets.
    def self.for(wallet)
      if wallet.applied_taxes.loaded?
        wallet.applied_taxes.sort_by { [it.created_at, it.id] }.reverse.filter_map(&:tax)
      else
        wallet.taxes.merge(::CatalogWalletAppliedTax.order(::CursorPagination::DEFAULT_SORT))
      end
    end
  end
end
