# frozen_string_literal: true

module Resolvers
  module Entitlement
    class PrivilegeResolver < Resolvers::BaseResolver
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "features:view"

      description "Query a single privilege"

      argument :id, ID, required: true, description: "Unique ID of the privilege"

      type Types::Entitlement::PrivilegeObject, null: false

      def resolve(id:)
        current_organization.privileges.find(id)
      rescue ActiveRecord::RecordNotFound
        not_found_error(resource: "privilege")
      end
    end
  end
end
