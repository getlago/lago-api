# frozen_string_literal: true

module Types
  module CatalogWallets
    module Scope
      class Object < Types::BaseObject
        graphql_name "WalletScope"
        description "An entry of a wallet scope: fee types, a product, or filters of a product"

        field :type, TypeEnum, null: false

        field :fee_types, [FeeTypeEnum], null: true
        field :product_code, String, null: true
        field :product_filter_codes, [String], null: true
        field :with_product_filters, Boolean, null: true
      end
    end
  end
end
