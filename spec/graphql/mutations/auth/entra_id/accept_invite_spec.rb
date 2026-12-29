# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Auth::EntraId::AcceptInvite, :premium, cache: :memory do
  let_it_be(:organization, refind: true) { create_default(:organization, premium_integrations: ["entra_id"]) }
  let(:invite) { create(:invite, email: "foo@bar.com", organization:) }
  let(:entra_id_integration) { create(:entra_id_integration, domain: "bar.com", organization:) }
  let(:lago_http_client) { instance_double(LagoHttpClient::Client) }
  let(:entra_id_token_response) { {"access_token" => "access_token"} }
  let(:entra_id_userinfo_response) { {"email" => "foo@bar.com"} }
  let(:state) { SecureRandom.uuid }

  let(:mutation) do
    <<~GQL
      mutation($input: EntraIdAcceptInviteInput!) {
        entraIdAcceptInvite(input: $input) {
          user {
            email
          }
          token
        }
      }
    GQL
  end

  before do
    invite
    entra_id_integration

    organization.enable_entra_id_authentication!

    Rails.cache.write(state, "foo@bar.com")

    allow(LagoHttpClient::Client).to receive(:new).and_return(lago_http_client)
    allow(lago_http_client).to receive(:post_url_encoded).and_return(entra_id_token_response)
    allow(lago_http_client).to receive(:get).and_return(entra_id_userinfo_response)
  end

  it "returns logged user" do
    result = execute_graphql(
      query: mutation,
      variables: {
        input: {
          state:,
          code: "code",
          inviteToken: invite.token
        }
      }
    )

    response = result["data"]["entraIdAcceptInvite"]

    expect(response["user"]["email"]).to eq("foo@bar.com")
    expect(response["token"]).to be_present
  end

  context "when email domain is not configured with an integration" do
    let(:entra_id_integration) { nil }

    it "returns an error" do
      result = execute_graphql(
        query: mutation,
        variables: {
          input: {
            state:,
            code: "code",
            inviteToken: invite.token
          }
        }
      )

      response = result["errors"].first["extensions"]

      expect(response["status"]).to eq(422)
      expect(response["details"]["base"]).to include("domain_not_configured")
    end
  end

  context "when the identity provider answers with an HTTP error" do
    let(:log_output) { StringIO.new }
    let(:provider_error) do
      LagoHttpClient::HttpError.new(
        "400",
        {error: "invalid_grant", error_description: "person@idp.example.com", access_token: "leaked-body-token"}.to_json,
        URI("https://idp.example.com/token"),
        response_headers: {"x-user" => "person@idp.example.com", "x-token" => "leaked-header-token"}
      )
    end

    before do
      allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
      allow(lago_http_client).to receive(:post_url_encoded).and_raise(provider_error)
    end

    it "returns a clean error and exposes no secret or email" do
      result = execute_graphql(
        query: mutation,
        variables: {
          input: {
            state:,
            code: "secret-authorization-code",
            inviteToken: invite.token
          }
        }
      )

      response = result["errors"].first["extensions"]

      expect(response["status"]).to eq(422)
      expect(response["details"]["base"]).to eq(["entra_id_request_error"])
      expect(log_output.string.scan("sso_provider_request_failed").size).to eq(1)

      [
        "leaked-body-token",
        "leaked-header-token",
        "person@idp.example.com",
        "foo@bar.com",
        "secret-authorization-code",
        state,
        entra_id_integration.client_secret
      ].each do |sensitive_value|
        expect(result.to_h.to_json).not_to include(sensitive_value)
        expect(log_output.string).not_to include(sensitive_value)
      end
    end
  end

  context "when the invite acceptance starts with the authorize mutation" do
    let(:authorize_mutation) do
      <<~GQL
        mutation($input: EntraIdAuthorizeInput!) {
          entraIdAuthorize(input: $input) {
            url
          }
        }
      GQL
    end
    let(:authorize_result) do
      execute_graphql(
        query: authorize_mutation,
        variables: {
          input: {
            email: "foo@bar.com",
            inviteToken: invite.token
          }
        }
      )
    end
    let(:authorize_params) { Rack::Utils.parse_query(URI.parse(authorize_result["data"]["entraIdAuthorize"]["url"]).query) }
    let(:code_verifier) { Rails.cache.read(authorize_params["state"])["code_verifier"] }
    let(:callback_result) do
      execute_graphql(
        query: mutation,
        variables: {
          input: {
            state: authorize_params["state"],
            code: "code",
            inviteToken: invite.token
          }
        }
      )
    end

    # The callback consumes the state, so the verifier is read before it.
    before { code_verifier }

    it "sends the verifier of the challenge and returns it in no response" do
      response = callback_result["data"]["entraIdAcceptInvite"]

      expect(response["user"]["email"]).to eq("foo@bar.com")
      expect(response["token"]).to be_present
      expect(lago_http_client).to have_received(:post_url_encoded).with(hash_including(code_verifier:), {}).once
      expect(Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false))
        .to eq(authorize_params["code_challenge"])
      expect(authorize_result.to_h.to_json).not_to include(code_verifier)
      expect(callback_result.to_h.to_json).not_to include(code_verifier)
    end

    context "when the identity provider refuses the verifier" do
      let(:log_output) { StringIO.new }
      let(:provider_error) do
        LagoHttpClient::HttpError.new("400", {error: "invalid_grant"}.to_json, URI("https://idp.example.com/token"))
      end

      before do
        allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
        allow(lago_http_client).to receive(:post_url_encoded).and_raise(provider_error)
      end

      it "returns a clean error and exposes no verifier" do
        response = callback_result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["details"]["base"]).to eq(["entra_id_request_error"])
        expect(lago_http_client).to have_received(:post_url_encoded).with(hash_including(code_verifier:), {}).once
        expect(log_output.string).to include("sso_provider_request_failed")
        expect(log_output.string).not_to include(code_verifier)
        expect(callback_result.to_h.to_json).not_to include(code_verifier)
      end
    end
  end
end
