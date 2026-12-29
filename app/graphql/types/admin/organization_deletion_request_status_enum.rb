# frozen_string_literal: true

module Types
  module Admin
    class OrganizationDeletionRequestStatusEnum < Types::BaseEnum
      graphql_name "AdminOrganizationDeletionRequestStatusEnum"

      OrganizationDeletionRequest::STATUSES.each_value do |status|
        value status
      end
    end
  end
end
