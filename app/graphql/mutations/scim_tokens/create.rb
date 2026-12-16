# frozen_string_literal: true

module Mutations
  module ScimTokens
    class Create < BaseMutation
      include AuthenticableApiUser
      include RequiredOrganization
      include RequiresAdminMembership

      REQUIRED_PERMISSION = "scim:update"

      graphql_name "CreateScimToken"
      description "Creates a new SCIM token"

      input_object_class Types::ScimTokens::CreateInput

      type Types::ScimTokens::CreatedObject

      def resolve(**args)
        result = ::ScimTokens::CreateService.call(
          organization: current_organization,
          name: args[:name],
          expires_at: args[:expires_at]
        )

        result.success? ? result.scim_token : result_error(result)
      end
    end
  end
end
