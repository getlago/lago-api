# frozen_string_literal: true

module Scim
  # The RFC 7643 section 5 description of the SCIM features Lago supports, the same for every organization.
  class ServiceProviderConfigSerializer
    SCHEMA = "urn:ietf:params:scim:schemas:core:2.0:ServiceProviderConfig"

    def serialize
      {
        schemas: [SCHEMA],
        patch: {supported: true},
        bulk: {supported: false, maxOperations: 0, maxPayloadSize: 0},
        filter: {supported: true, maxResults: Scim::ListPagination::MAX_COUNT},
        changePassword: {supported: false},
        sort: {supported: false},
        etag: {supported: false},
        authenticationSchemes: [
          {
            type: "oauthbearertoken",
            name: "OAuth Bearer Token",
            description: "Authentication with a Lago SCIM token sent in the Authorization header"
          }
        ],
        meta: Scim::MetaSerializer.new(resource_type: "ServiceProviderConfig", path: "ServiceProviderConfig").serialize
      }
    end
  end
end
