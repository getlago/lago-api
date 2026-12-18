# frozen_string_literal: true

module Types
  module CatalogWallets
    module Scope
      class FeeTypeEnum < Types::BaseEnum
        graphql_name "WalletScopeFeeTypeEnum"

        ::CatalogWalletSelector::FEE_TYPES.each_value do |fee_type|
          value fee_type
        end
      end
    end
  end
end
