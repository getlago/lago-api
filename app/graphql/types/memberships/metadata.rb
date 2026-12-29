# frozen_string_literal: true

module Types
  module Memberships
    class Metadata < GraphqlPagination::CollectionMetadataType
      graphql_name "Metadata"

      field :admin_count, Integer, null: false

      def admin_count
        context[:current_organization].memberships.active.admins.count
      end
    end
  end
end
