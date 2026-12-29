# frozen_string_literal: true

class ValidateCatalogWalletSelectorsTargetMatchesType < ActiveRecord::Migration[8.1]
  def change
    validate_check_constraint :catalog_wallet_selectors, name: "catalog_wallet_selectors_target_matches_type"
  end
end
