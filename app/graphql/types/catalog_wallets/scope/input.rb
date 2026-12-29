# frozen_string_literal: true

module Types
  module CatalogWallets
    module Scope
      class Input < BaseInputObject
        graphql_name "WalletScopeInput"
        description "A scope entry of a wallet: `feeTypes`, `productCode` with `withProductFilters`, " \
          "or `productCode` with `productFilterCodes`"

        argument :fee_types, [FeeTypeEnum], required: false
        argument :product_code, String, required: false
        argument :product_filter_codes, [String], required: false
        argument :type, TypeEnum, required: true
        argument :with_product_filters, Boolean, required: false
      end
    end
  end
end
