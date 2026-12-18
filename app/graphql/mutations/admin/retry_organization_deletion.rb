# frozen_string_literal: true

module Mutations
  module Admin
    class RetryOrganizationDeletion < BaseMutation
      include AuthenticableAdminUser

      graphql_name "AdminRetryOrganizationDeletion"
      description "Sets a failed organization deletion request back to pending, so its purge starts again within the hour"

      input_object_class Types::Admin::RetryOrganizationDeletionInput
      type Types::Admin::OrganizationDeletionRequestType

      def resolve(deletion_request_id:, reason:)
        result = ::Admin::RetryOrganizationDeletionService.call(
          actor: current_user,
          deletion_request: OrganizationDeletionRequest.find_by(id: deletion_request_id),
          reason:
        )

        result.success? ? result.deletion_request : result_error(result)
      end
    end
  end
end
