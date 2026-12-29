# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::ServiceProviderConfigSerializer do
  subject(:serializer) { described_class.new }

  before { ENV["LAGO_API_URL"] = "https://api.example.com" }

  it "serializes the RFC 7643 service provider configuration" do
    expect(serializer.serialize).to eq(
      schemas: ["urn:ietf:params:scim:schemas:core:2.0:ServiceProviderConfig"],
      patch: {supported: true},
      bulk: {supported: false, maxOperations: 0, maxPayloadSize: 0},
      filter: {supported: true, maxResults: 100},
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
      meta: {
        resourceType: "ServiceProviderConfig",
        location: "https://api.example.com/scim/v2/ServiceProviderConfig"
      }
    )
  end
end
