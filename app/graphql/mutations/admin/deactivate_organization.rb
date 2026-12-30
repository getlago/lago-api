# frozen_string_literal: true

module Mutations
  module Admin
    class DeactivateOrganization < BaseMutation
      # Included first, so the admin checks run before it. With self-serve off every organization counts as active, so
      # a deactivation would not be enforced.
      include RequiresSelfServe
      include AuthenticableAdminUser

      graphql_name "AdminDeactivateOrganization"
      description "Deactivates a production organization: its API, app and billing stop until CS reactivates it"

      input_object_class Types::Admin::DeactivateOrganizationInput
      type Types::Admin::OrganizationType

      def resolve(organization_id:, reason:, note: nil)
        result = ::Organizations::DeactivateService.call(
          organization: Organization.find_by(id: organization_id),
          actor: current_user,
          reason:,
          note:
        )

        result.success? ? result.organization : result_error(result)
      end
    end
  end
end
