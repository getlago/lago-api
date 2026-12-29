# frozen_string_literal: true

module Types
  module ChargeModels
    class GraduatedPercentageRange < Types::BaseObject
      graphql_name "GraduatedPercentageRange"

      field :from_value, Float, null: false
      field :to_value, Float, null: true

      field :flat_amount, String, null: false
      field :rate, String, null: false
    end
  end
end
