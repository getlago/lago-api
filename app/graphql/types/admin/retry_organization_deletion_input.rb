# frozen_string_literal: true

module Types
  module Admin
    class RetryOrganizationDeletionInput < BaseInputObject
      graphql_name "AdminRetryOrganizationDeletionInput"
      description "Retry organization deletion input arguments"

      argument :deletion_request_id, ID, required: true
      argument :reason, String, required: true
    end
  end
end
