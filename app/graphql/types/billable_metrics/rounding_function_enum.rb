# frozen_string_literal: true

module Types
  module BillableMetrics
    class RoundingFunctionEnum < Types::BaseEnum
      graphql_name "RoundingFunctionEnum"

      BillableMetric::ROUNDING_FUNCTIONS.values.each do |type|
        value type
      end
    end
  end
end
