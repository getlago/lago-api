# frozen_string_literal: true

module Types
  module Admin
    class ReactivateOrganizationInput < BaseInputObject
      graphql_name "AdminReactivateOrganizationInput"
      description "Reactivate organization input arguments"

      argument :note, String, required: true, description: "Why the organization reopens, at most 400 characters"
      argument :organization_id, ID, required: true
    end
  end
end
