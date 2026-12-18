# frozen_string_literal: true

module Types
  module RateProperties
    # Charge properties with catalog tiers, which only carry their upper bound.
    class PropertiesInput < Types::BaseInputObject
      graphql_name "RatePropertiesInput"

      argument :amount, String, required: false
      argument :custom_properties, GraphQL::Types::JSON, required: false
      argument :fixed_amount, String, required: false
      argument :free_units, GraphQL::Types::BigInt, required: false
      argument :free_units_per_events, GraphQL::Types::BigInt, required: false
      argument :free_units_per_total_aggregation, String, required: false
      argument :graduated_percentage_ranges, [Types::RateProperties::PercentageTierInput], required: false
      argument :graduated_ranges, [Types::RateProperties::TierInput], required: false
      argument :package_size, GraphQL::Types::BigInt, required: false
      argument :per_transaction_max_amount, String, required: false
      argument :per_transaction_min_amount, String, required: false
      argument :presentation_group_keys, [Types::Charges::PresentationGroupKeyInput], required: false
      argument :rate, String, required: false
      argument :volume_ranges, [Types::RateProperties::TierInput], required: false
    end
  end
end
