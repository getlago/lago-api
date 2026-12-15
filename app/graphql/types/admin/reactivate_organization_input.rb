# frozen_string_literal: true

module Types
  module Admin
    class ReactivateOrganizationInput < BaseInputObject
      graphql_name "AdminReactivateOrganizationInput"
      description "Reactivate organization input arguments"

      argument :note, String, required: false, description: "At most 400 characters"
      argument :organization_id, ID, required: true
    end
  end
end
