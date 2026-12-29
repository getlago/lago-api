# frozen_string_literal: true

module Types
  module Products
    class ProductTypeEnum < Types::BaseEnum
      graphql_name "ProductTypeEnum"

      Product::PRODUCT_TYPES.keys.each do |type|
        value type
      end
    end
  end
end
