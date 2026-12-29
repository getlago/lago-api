# frozen_string_literal: true

module Mutations
  module ScimTokens
    class Revoke < BaseMutation
      include AuthenticableApiUser
      include RequiredOrganization
      include RequiresAdminMembership

      REQUIRED_PERMISSION = "scim:update"

      graphql_name "RevokeScimToken"
      description "Revokes a SCIM token"

      argument :id, ID, required: true

      type Types::ScimTokens::Object

      def resolve(id:)
        result = ::ScimTokens::RevokeService.call(scim_token: current_organization.scim_tokens.find_by(id:))

        result.success? ? result.scim_token : result_error(result)
      end
    end
  end
end
