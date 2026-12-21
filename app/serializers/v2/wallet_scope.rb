# frozen_string_literal: true

module V2
  module WalletScope
    SELECTORS_PRELOAD = {selectors: [:product, {product_filter: :product}]}.freeze

    def self.entries(selectors)
      groups = {}

      selectors.sort_by { [it.created_at, it.id] }.each do |selector|
        case selector.selector_type
        when "product"
          groups[selector.id] = {type: "contract", product_code: selector.product.code, with_product_filters: selector.with_product_filters}
        when "product_filters"
          product_filter = selector.product_filter
          group = groups[[:product_filters, product_filter.product_id]] ||=
            {type: "contract", product_code: product_filter.product.code, product_filter_codes: []}
          group[:product_filter_codes] << product_filter.code
        when "fee_type"
          group = groups[:fee_types] ||= {type: "contract", fee_types: []}
          group[:fee_types] << selector.fee_type
        end
      end

      groups.values
    end

    private

    def scope_of(wallet)
      ActiveRecord::Associations::Preloader.new(records: [wallet], associations: self.class::PRELOADS).call
      WalletScope.entries(wallet.selectors)
    end
  end
end
