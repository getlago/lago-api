# frozen_string_literal: true

module Mutations
  module Admin
    class RequestOrganizationDeletion < BaseMutation
      include AuthenticableAdminUser

      graphql_name "AdminRequestOrganizationDeletion"
      description "Requests the deletion of an organization and its sandbox, purged as soon as their billing is settled"

      input_object_class Types::Admin::RequestOrganizationDeletionInput
      type Types::Admin::OrganizationType

      def resolve(organization_id:, organization_name:, reason:)
        result = ::Admin::RequestOrganizationDeletionService.call(
          actor: current_user,
          organization: Organization.find_by(id: organization_id),
          organization_name:,
          reason:
        )

        result.success? ? result.organization : result_error(result)
      end
    end
  end
end
