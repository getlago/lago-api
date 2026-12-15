# frozen_string_literal: true

module Resolvers
  class ScimTokensResolver < Resolvers::BaseResolver
    include AuthenticableApiUser
    include RequiredOrganization
    include RequiresAdminMembership

    REQUIRED_PERMISSION = "scim:view"

    description "Query the SCIM tokens of current organization"

    argument :limit, Integer, required: false
    argument :page, Integer, required: false

    type Types::ScimTokens::Object.collection_type, null: false

    def resolve(page: nil, limit: nil)
      current_organization.scim_tokens.order(created_at: :asc, id: :asc).page(page).per(limit)
    end
  end
end
