# frozen_string_literal: true

module Types
  module CatalogWallets
    module Scope
      class TypeEnum < Types::BaseEnum
        graphql_name "WalletScopeTypeEnum"

        # The only type CatalogWalletSelectors::ValidateScopeService accepts.
        value "contract"
      end
    end
  end
end
