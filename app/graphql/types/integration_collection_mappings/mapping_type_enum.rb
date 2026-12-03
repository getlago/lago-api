# frozen_string_literal: true

module Types
  module IntegrationCollectionMappings
    class MappingTypeEnum < Types::BaseEnum
      graphql_name "MappingTypeEnum"

      ::IntegrationCollectionMappings::BaseCollectionMapping::MAPPING_TYPES.each do |type|
        value type
      end
    end
  end
end
