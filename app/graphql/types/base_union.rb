# frozen_string_literal: true

module Types
  class BaseUnion < GraphQL::Schema::Union
    graphql_name "BaseUnion"

    extend GraphqlPagination::CollectionType
  end
end
