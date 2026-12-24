# frozen_string_literal: true

module Types
  module RateProperties
    # Charge properties with catalog tiers, resolved from ::RateProperties.present.
    class Properties < Types::BaseObject
      graphql_name "RateProperties"

      field :amount, String, null: true
      field :custom_properties, GraphQL::Types::JSON, null: true
      field :fixed_amount, String, null: true
      field :free_units, GraphQL::Types::BigInt, null: true
      field :free_units_per_events, GraphQL::Types::BigInt, null: true
      field :free_units_per_total_aggregation, String, null: true
      field :graduated_percentage_ranges, [Types::RateProperties::PercentageTier], null: true
      field :graduated_ranges, [Types::RateProperties::Tier], null: true
      field :package_size, GraphQL::Types::BigInt, null: true
      field :per_transaction_max_amount, String, null: true
      field :per_transaction_min_amount, String, null: true
      field :presentation_group_keys, [Types::Charges::PresentationGroupKey], null: true
      field :rate, String, null: true
      field :volume_ranges, [Types::RateProperties::Tier], null: true
    end
  end
end
