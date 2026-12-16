# frozen_string_literal: true

# Guards wallets v2 mutations/resolvers: requires the catalog_wallets flag.
module RequiresCatalogWallets
  def ready?(**args)
    raise forbidden_error(code: "feature_unavailable") unless current_organization&.catalog_wallets_enabled?

    super
  end
end
