# frozen_string_literal: true

module Mutations
  module Admin
    class ReactivateOrganization < BaseMutation
      # Included first, so the admin checks run before it. With self-serve off every organization counts as active, so
      # there is nothing to reactivate.
      include RequiresSelfServe
      include AuthenticableAdminUser

      graphql_name "AdminReactivateOrganization"
      description "Reactivates an organization that CS deactivated: it opens as active"

      input_object_class Types::Admin::ReactivateOrganizationInput
      type Types::Admin::OrganizationType

      def resolve(organization_id:, note: nil)
        result = ::Organizations::ReactivateService.call(
          organization: Organization.find_by(id: organization_id),
          actor: current_user,
          note:
        )

        result.success? ? result.organization : result_error(result)
      end
    end
  end
end
