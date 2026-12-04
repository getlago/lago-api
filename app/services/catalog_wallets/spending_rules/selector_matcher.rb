# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module SelectorMatcher
      # Reads loaded associations only: callers preload the selectors and each fee's
      # contract_rate_card: {rate_card: :product}.
      def self.match?(selectors, fee)
        selectors.empty? || selectors.any? { |selector| matches?(selector, fee) }
      end

      def self.matches?(selector, fee)
        rate_card = fee.contract_rate_card.rate_card

        case selector.selector_type
        when "fee_type"
          selector.fee_type == rate_card.product.product_type
        when "product_category"
          selector.product_category_id == rate_card.product.product_category_id
        when "product"
          rate_card.in_product_scope?(
            product_id: selector.product_id,
            product_filter_id: nil,
            with_product_filters: selector.with_product_filters
          )
        when "product_filters"
          rate_card.in_product_scope?(
            product_id: nil,
            product_filter_id: selector.product_filter_id,
            with_product_filters: false
          )
        end
      end
      private_class_method :matches?
    end
  end
end
