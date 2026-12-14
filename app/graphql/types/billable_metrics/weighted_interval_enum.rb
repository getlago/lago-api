# frozen_string_literal: true

module Types
  module BillableMetrics
    class WeightedIntervalEnum < Types::BaseEnum
      graphql_name "WeightedIntervalEnum"

      BillableMetric::WEIGHTED_INTERVAL.values.each do |type|
        value type
      end
    end
  end
end
