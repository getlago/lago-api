# frozen_string_literal: true

module Types
  module Coupons
    class LimitationInput < BaseInputObject
      graphql_name "LimitationInput"

      argument :billable_metric_ids, [ID], required: false
      argument :fee_types, [Types::Coupons::LimitationFeeTypesEnum], required: false
      argument :plan_ids, [ID], required: false
    end
  end
end
