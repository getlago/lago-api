# frozen_string_literal: true

module Types
  module CatalogWallets
    class TaxApplicationEnum < Types::BaseEnum
      graphql_name "WalletTaxApplicationEnum"

      ::CatalogWalletSettings::TAX_APPLICATIONS.each_value do |tax_application|
        value tax_application
      end
    end
  end
end
