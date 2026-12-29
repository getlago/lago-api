# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Auth::EntraId::AcceptInvite, :premium, cache: :memory do
  include SsoIdTokenHelper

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

    context "with a state secret hash" do
      let(:state_secret) { "A" * 43 }
      let(:state_secret_hash) { "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a" }
      let(:authorize_result) do
        execute_graphql(
          query: authorize_mutation,
          variables: {input: {email: "foo@bar.com", inviteToken: invite.token, stateSecretHash: state_secret_hash}}
        )
      end

      def callback(**secret_input)
        execute_graphql(
          query: mutation,
          variables: {input: {state: authorize_params["state"], code: "code", inviteToken: invite.token, **secret_input}}
        )
      end

      it "completes the invite acceptance with the matching secret and returns neither value" do
        result = callback(stateSecret: state_secret)

        expect(result["errors"]).to be_nil
        expect(result["data"]["entraIdAcceptInvite"]).to match("user" => {"email" => "foo@bar.com"}, "token" => be_present)
        [authorize_result, result].each do |response|
          expect(response.to_h.to_json).not_to include(state_secret)
          expect(response.to_h.to_json).not_to include(state_secret_hash)
        end
      end

      [
        ["missing", {}],
        ["null", {stateSecret: nil}],
        ["wrong", {stateSecret: "B" * 43}]
      ].each do |description, secret_input|
        it "refuses the invite acceptance whose secret is #{description} and consumes the state" do
          response = callback(**secret_input)["errors"].first["extensions"]

          expect(response["status"]).to eq(422)
          expect(response["details"]["base"]).to eq(["invalid_state_secret"])
          expect(lago_http_client).not_to have_received(:post_url_encoded)
          expect(lago_http_client).not_to have_received(:get)
          expect(invite.reload).to be_pending

          retried_response = callback(stateSecret: state_secret)["errors"].first["extensions"]
          expect(retried_response["details"]["base"]).to eq(["state_not_found"])
        end
      end

      context "with captured logs" do
        let(:log_output) { StringIO.new }

        before { allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output)) }

        it "exposes neither a wrong secret nor the hash" do
          result = callback(stateSecret: "B" * 43)

          expect(result["errors"].first["extensions"]["details"]["base"]).to eq(["invalid_state_secret"])
          ["B" * 43, state_secret_hash].each do |private_value|
            expect(result.to_h.to_json).not_to include(private_value)
            expect(log_output.string).not_to include(private_value)
          end
        end
      end
    end

    it "ignores a state secret when authorize received no hash" do
      result = execute_graphql(
        query: mutation,
        variables: {input: {state: authorize_params["state"], code: "code", inviteToken: invite.token, stateSecret: "A" * 43}}
      )

      expect(result["errors"]).to be_nil
      expect(result["data"]["entraIdAcceptInvite"]).to match("user" => {"email" => "foo@bar.com"}, "token" => be_present)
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

    context "when the identity provider returns an ID token" do
      let(:log_output) { StringIO.new }
      let(:tenant_url) { "https://login.microsoftonline.com/#{entra_id_integration.tenant_id}" }
      let(:id_tokens) { [] }
      let(:token_nonces) { [] }
      let(:responses) { [] }
      let(:discovery_request) do
        stub_request(:get, "#{tenant_url}/v2.0/.well-known/openid-configuration?appid=#{entra_id_integration.client_id}")
          .to_return(body: {issuer: "#{tenant_url}/v2.0", jwks_uri: "#{tenant_url}/keys"}.to_json)
      end
      let(:keys_request) do
        stub_request(:get, "#{tenant_url}/keys")
          .to_return(body: {keys: [sso_public_jwk(sso_signing_key, kid: "key-1")]}.to_json)
      end

      before do
        allow(LagoHttpClient::Client).to receive(:new).and_call_original
        allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))
        stub_request(:post, "#{tenant_url}/oauth2/v2.0/token")
          .to_return { {body: {access_token: "access_token", id_token: id_tokens.last}.to_json} }
        stub_request(:get, "https://graph.microsoft.com/oidc/userinfo")
          .to_return(body: {email: "foo@bar.com", sub: "entra-user-sub"}.to_json)
        discovery_request
        keys_request
      end

      # Runs both mutations, as the front does, with a token holding the nonce of the authorize url or the given one.
      def complete_flow(nonce: nil)
        authorize_response = execute_graphql(query: authorize_mutation, variables: {input: {email: "foo@bar.com", inviteToken: invite.token}})
        url_params = Rack::Utils.parse_query(URI.parse(authorize_response["data"]["entraIdAuthorize"]["url"]).query)
        token_nonces << (nonce || url_params["nonce"])
        claims = {
          "iss" => "#{tenant_url}/v2.0",
          "aud" => entra_id_integration.client_id,
          "exp" => 5.minutes.from_now.to_i,
          "nonce" => token_nonces.last,
          "sub" => "entra-user-sub",
          "email" => "foo@bar.com"
        }
        id_tokens << sign_sso_id_token(claims)
        responses << execute_graphql(query: mutation, variables: {input: {state: url_params["state"], code: "code", inviteToken: invite.token}})
        responses.last
      end

      def expect_completed(result)
        expect(result["errors"]).to be_nil
        expect(result["data"]["entraIdAcceptInvite"]).to match("user" => {"email" => "foo@bar.com"}, "token" => be_present)
      end

      def expect_no_private_value
        expect(log_output.string).not_to include(*id_tokens, *token_nonces, "entra-user-sub", "foo@bar.com")
        expect(responses.map(&:to_h).to_json).not_to include(*id_tokens)
      end

      def sso_events
        log_output.string.lines(chomp: true).grep(/"event":"sso_/)
      end

      it "completes the invite acceptance and logs that the token is accepted" do
        expect_completed(complete_flow)

        expect(sso_events).to eq([sso_event_log("sso_id_token_accepted", entra_id_integration, nonce_checked: true)])
        expect(discovery_request).to have_been_requested.once
        expect(keys_request).to have_been_requested.once
        expect_no_private_value
      end

      it "completes the invite acceptance and logs the reason when the token has another nonce" do
        expect_completed(complete_flow(nonce: "other-nonce-value"))

        expect(sso_events).to eq([sso_event_log("sso_id_token_refused", entra_id_integration, mode: "observed", reason: "nonce")])
        expect_no_private_value
      end
    end
  end
end
