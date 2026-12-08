# frozen_string_literal: true

module Mutations
  module Invites
    class JoinOrganization < BaseMutation
      graphql_name "JoinOrganization"

      include AuthenticableApiUser

      description "Joins the organization of an Invite as the authenticated user"

      argument :token, String, required: true, description: "Unique token of the Invite"

      type Types::MembershipType

      def resolve(token:)
        result = ::Invites::JoinService.call(
          token:,
          user: context[:current_user],
          login_method: context[:login_method],
          sso_claims: context[:session_claims].to_h.slice(:sso_organization_id, :sso_issuer)
        )

        result.success? ? result.membership : result_error(result)
      end
    end
  end
end
