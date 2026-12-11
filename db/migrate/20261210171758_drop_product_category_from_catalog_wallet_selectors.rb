# frozen_string_literal: true

class DropProductCategoryFromCatalogWalletSelectors < ActiveRecord::Migration[8.1]
  def up
    safety_assured do
      execute "DELETE FROM catalog_wallet_selectors WHERE selector_type = 'product_category'"
      remove_check_constraint :catalog_wallet_selectors, name: "catalog_wallet_selectors_target_matches_type"
      remove_column :catalog_wallet_selectors, :product_category_id

      rename_enum :catalog_wallet_selector_type, :catalog_wallet_selector_type_old
      create_enum :catalog_wallet_selector_type, %w[fee_type product product_filters]
      change_column :catalog_wallet_selectors, :selector_type, :enum,
        enum_type: :catalog_wallet_selector_type,
        using: "selector_type::text::catalog_wallet_selector_type"
      drop_enum :catalog_wallet_selector_type_old
    end

    add_check_constraint :catalog_wallet_selectors,
      <<~SQL.squish,
        num_nonnulls(fee_type, product_id, product_filter_id) = 1
        AND CASE selector_type
          WHEN 'fee_type' THEN fee_type IS NOT NULL
          WHEN 'product' THEN product_id IS NOT NULL
          WHEN 'product_filters' THEN product_filter_id IS NOT NULL
        END
        AND (selector_type = 'product' OR NOT with_product_filters)
      SQL
      name: "catalog_wallet_selectors_target_matches_type",
      validate: false,
      if_not_exists: true
  end
end
