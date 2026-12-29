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

  context "with a state secret hash", cache: :memory do
    let(:state_secret_hash) { "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a" }
    let(:log_output) { StringIO.new }
    let(:result) do
      execute_graphql(
        query: mutation,
        variables: {input: {email: "foo@#{entra_id_integration.domain}", stateSecretHash: state_secret_hash}}
      )
    end
    let(:url) { result["data"]["entraIdAuthorize"]["url"] }
    let(:cached_state) { Rails.cache.read(Rack::Utils.parse_query(URI.parse(url).query)["state"]) }

    before do
      entra_id_integration
      allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
      allow(Rails.cache).to receive(:write).and_call_original
    end

    it "stores the hash in the state and exposes it nowhere" do
      expect(url).to be_present
      expect(cached_state["state_secret_hash"]).to eq(state_secret_hash)
      expect(result.to_h.to_json).not_to include(state_secret_hash)
      expect(log_output.string).not_to include(state_secret_hash)
    end

    context "when the hash is null" do
      let(:state_secret_hash) { nil }

      it "returns the url and stores no hash" do
        expect(url).to be_present
        expect(cached_state).to include("email" => "foo@#{entra_id_integration.domain}")
        expect(cached_state).not_to have_key("state_secret_hash")
      end
    end

    context "when the hash is malformed" do
      let(:state_secret_hash) { "0F007385B6F9D4B7EEB2748605AFE1A984A0A3BFA3F014D09E2A784CE9E5CD1A" }

      it "returns an error, caches nothing and exposes the value nowhere" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["details"]["base"]).to eq(["invalid_state_secret_hash"])
        expect(result.dig("data", "entraIdAuthorize", "url")).to be_nil
        expect(Rails.cache).not_to have_received(:write)
        expect(result.to_h.to_json).not_to include(state_secret_hash)
        expect(log_output.string).not_to include(state_secret_hash)
      end
    end

    context "when the hash is empty" do
      let(:state_secret_hash) { "" }

      it "returns an error and caches nothing" do
        expect(result["errors"].first["extensions"]["details"]["base"]).to eq(["invalid_state_secret_hash"])
        expect(result.dig("data", "entraIdAuthorize", "url")).to be_nil
        expect(Rails.cache).not_to have_received(:write)
      end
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
