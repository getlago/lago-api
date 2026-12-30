# frozen_string_literal: true

module Types
  module Admin
    class DeactivateOrganizationInput < BaseInputObject
      graphql_name "AdminDeactivateOrganizationInput"
      description "Deactivate organization input arguments"

      argument :note, String, required: false, description: "Required for the other reason, at most 400 characters"
      argument :organization_id, ID, required: true
      argument :reason, Types::Admin::DeactivationReasonEnum, required: true
    end
  end
end
