# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Auth::EntraId::Authorize do
  let_it_be(:organization) { create_default(:organization) }
  let(:user) { create(:user) }
  let(:entra_id_integration) { create(:entra_id_integration) }

  let(:mutation) do
    <<~GQL
      mutation($input: EntraIdAuthorizeInput!) {
        entraIdAuthorize(input: $input) {
          url
        }
      }
    GQL
  end

  it "returns authorize url" do
    result = execute_graphql(
      query: mutation,
      variables: {
        input: {
          email: "foo@#{entra_id_integration.domain}"
        }
      }
    )

    response = result["data"]["entraIdAuthorize"]

    expect(response["url"]).to include(entra_id_integration.tenant_id)
  end

  it "returns the PKCE challenge without the verifier", cache: :memory do
    result = execute_graphql(
      query: mutation,
      variables: {
        input: {
          email: "foo@#{entra_id_integration.domain}"
        }
      }
    )

    url_params = Rack::Utils.parse_query(URI.parse(result["data"]["entraIdAuthorize"]["url"]).query)
    code_verifier = Rails.cache.read(url_params["state"])["code_verifier"]

    expect(url_params["code_challenge_method"]).to eq("S256")
    expect(url_params["code_challenge"]).to be_present
    expect(code_verifier).to be_present
    expect(result.to_h.to_json).not_to include(code_verifier)
  end

  it "returns the nonce of the cached state", cache: :memory do
    result = execute_graphql(
      query: mutation,
      variables: {
        input: {
          email: "foo@#{entra_id_integration.domain}"
        }
      }
    )

    url_params = Rack::Utils.parse_query(URI.parse(result["data"]["entraIdAuthorize"]["url"]).query)

    expect(url_params["nonce"]).to be_present
    expect(url_params["nonce"]).to eq(Rails.cache.read(url_params["state"])["nonce"])
  end

  context "when email domain is not configured with an integration" do
    it "returns an error" do
      result = execute_graphql(
        query: mutation,
        variables: {
          input: {
            email: "foo@b.ar"
          }
        }
      )

      response = result["errors"].first["extensions"]

      expect(response["status"]).to eq(422)
      expect(response["details"]["base"]).to include("domain_not_configured")
    end
  end

  context "when invite token is provided" do
    let(:invite) { create(:invite, email: "foo@#{entra_id_integration.domain}") }

    it "returns authorize url" do
      result = execute_graphql(
        query: mutation,
        variables: {
          input: {
            email: "foo@#{entra_id_integration.domain}",
            inviteToken: invite.token
          }
        }
      )

      response = result["data"]["entraIdAuthorize"]

      expect(response["url"]).to include(entra_id_integration.tenant_id)
    end

    it "returns the nonce of the cached state", cache: :memory do
      result = execute_graphql(
        query: mutation,
        variables: {
          input: {
            email: "foo@#{entra_id_integration.domain}",
            inviteToken: invite.token
          }
        }
      )

      url_params = Rack::Utils.parse_query(URI.parse(result["data"]["entraIdAuthorize"]["url"]).query)

      expect(url_params["nonce"]).to be_present
      expect(url_params["nonce"]).to eq(Rails.cache.read(url_params["state"])["nonce"])
    end
  end
end
