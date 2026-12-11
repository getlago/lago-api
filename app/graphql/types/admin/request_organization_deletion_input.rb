# frozen_string_literal: true

module Types
  module Admin
    class RequestOrganizationDeletionInput < BaseInputObject
      graphql_name "AdminRequestOrganizationDeletionInput"
      description "Request organization deletion input arguments"

      argument :organization_id, ID, required: true
      argument :organization_name, String, required: true, description: "Retyped to confirm the organization"
      argument :reason, String, required: true
    end
  end
end
