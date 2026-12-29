# frozen_string_literal: true

module Types
  module Coupons
    class LimitationFeeTypesEnum < Types::BaseEnum
      graphql_name "CouponLimitationFeeTypesEnum"

      Coupon::LIMITATION_FEE_TYPES.each do |type|
        value type
      end
    end
  end
end
