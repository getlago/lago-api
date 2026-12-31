# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Auth::Okta::Login, :premium, cache: :memory do
  include SsoIdTokenHelper

  let(:okta_integration) { create(:okta_integration, domain: "bar.com", organization_name: "foo") }
  let(:lago_http_client) { instance_double(LagoHttpClient::Client) }
  let(:okta_token_response) { {"access_token" => "access_token"} }
  let(:okta_userinfo_response) { {"email" => "foo@bar.com"} }
  let(:state) { SecureRandom.uuid }

  let(:mutation) do
    <<~GQL
      mutation($input: OktaLoginInput!) {
        oktaLogin(input: $input) {
          user {
            email
          }
          token
        }
      }
    GQL
  end

  before do
    okta_integration

    if okta_integration
      okta_integration.organization.premium_integrations << "okta"
      okta_integration.organization.save!
      okta_integration.organization.enable_okta_authentication!
    end

    Rails.cache.write(state, "foo@bar.com")

    allow(LagoHttpClient::Client).to receive(:new).and_return(lago_http_client)
    allow(lago_http_client).to receive(:post_url_encoded).and_return(okta_token_response)
    allow(lago_http_client).to receive(:get).and_return(okta_userinfo_response)
  end

  it "returns logged user" do
    result = execute_graphql(
      query: mutation,
      variables: {
        input: {
          state:,
          code: "code"
        }
      }
    )

    response = result["data"]["oktaLogin"]

    expect(response["user"]["email"]).to eq("foo@bar.com")
    expect(response["token"]).to be_present
  end

  context "when email domain is not configured with an integration" do
    let(:okta_integration) { nil }

    it "returns an error" do
      result = execute_graphql(
        query: mutation,
        variables: {
          input: {
            state:,
            code: "code"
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
            code: "secret-authorization-code"
          }
        }
      )

      response = result["errors"].first["extensions"]

      expect(response["status"]).to eq(422)
      expect(response["details"]["base"]).to eq(["okta_request_error"])
      expect(log_output.string.scan("sso_provider_request_failed").size).to eq(1)

      [
        "leaked-body-token",
        "leaked-header-token",
        "person@idp.example.com",
        "foo@bar.com",
        "secret-authorization-code",
        state,
        okta_integration.client_secret
      ].each do |sensitive_value|
        expect(result.to_h.to_json).not_to include(sensitive_value)
        expect(log_output.string).not_to include(sensitive_value)
      end
    end
  end

  context "when the login starts with the authorize mutation" do
    let(:authorize_mutation) do
      <<~GQL
        mutation($input: OktaAuthorizeInput!) {
          oktaAuthorize(input: $input) {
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
            email: "foo@bar.com"
          }
        }
      )
    end
    let(:authorize_params) { Rack::Utils.parse_query(URI.parse(authorize_result["data"]["oktaAuthorize"]["url"]).query) }
    let(:code_verifier) { Rails.cache.read(authorize_params["state"])["code_verifier"] }
    let(:callback_result) do
      execute_graphql(
        query: mutation,
        variables: {
          input: {
            state: authorize_params["state"],
            code: "code"
          }
        }
      )
    end

    # The callback consumes the state, so the verifier is read before it.
    before { code_verifier }

    it "sends the verifier of the challenge and returns it in no response" do
      response = callback_result["data"]["oktaLogin"]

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
          variables: {input: {email: "foo@bar.com", stateSecretHash: state_secret_hash}}
        )
      end

      def callback(**secret_input)
        execute_graphql(
          query: mutation,
          variables: {input: {state: authorize_params["state"], code: "code", **secret_input}}
        )
      end

      it "completes the login with the matching secret and returns neither value" do
        result = callback(stateSecret: state_secret)

        expect(result["errors"]).to be_nil
        expect(result["data"]["oktaLogin"]).to match("user" => {"email" => "foo@bar.com"}, "token" => be_present)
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
        it "refuses the login whose secret is #{description} and consumes the state" do
          response = callback(**secret_input)["errors"].first["extensions"]

          expect(response["status"]).to eq(422)
          expect(response["details"]["base"]).to eq(["invalid_state_secret"])
          expect(lago_http_client).not_to have_received(:post_url_encoded)
          expect(lago_http_client).not_to have_received(:get)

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
        variables: {input: {state: authorize_params["state"], code: "code", stateSecret: "A" * 43}}
      )

      expect(result["errors"]).to be_nil
      expect(result["data"]["oktaLogin"]).to match("user" => {"email" => "foo@bar.com"}, "token" => be_present)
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
        expect(response["details"]["base"]).to eq(["okta_request_error"])
        expect(lago_http_client).to have_received(:post_url_encoded).with(hash_including(code_verifier:), {}).once
        expect(log_output.string).to include("sso_provider_request_failed")
        expect(log_output.string).not_to include(code_verifier)
        expect(callback_result.to_h.to_json).not_to include(code_verifier)
      end
    end

    context "when Okta answers with an ID token" do
      let(:log_output) { StringIO.new }
      let(:nonce) { authorize_params["nonce"] }
      let(:claims) do
        {
          "iss" => "https://foo.okta.com",
          "aud" => okta_integration.client_id,
          "exp" => 5.minutes.from_now.to_i,
          "nonce" => nonce,
          "sub" => "okta-user-sub",
          "email" => "foo@bar.com"
        }
      end
      let(:id_token) { sign_sso_id_token(claims) }
      let(:discovery_request) do
        stub_request(:get, "https://foo.okta.com/.well-known/openid-configuration")
          .with(query: {client_id: okta_integration.client_id})
          .to_return(
            status: 200,
            body: {issuer: "https://foo.okta.com", jwks_uri: "https://foo.okta.com/oauth2/v1/keys"}.to_json
          )
      end
      let(:keys_request) do
        stub_request(:get, "https://foo.okta.com/oauth2/v1/keys")
          .to_return(status: 200, body: {keys: [sso_public_jwk(sso_signing_key, kid: "key-1")]}.to_json)
      end

      before do
        allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output, level: :info))
        allow(LagoHttpClient::Client).to receive(:new).and_call_original
        stub_token_response(id_token)
        stub_request(:get, "https://foo.okta.com/oauth2/v1/userinfo")
          .to_return(status: 200, body: {sub: "okta-user-sub", email: "foo@bar.com"}.to_json)
        discovery_request
        keys_request
      end

      def stub_token_response(id_token)
        stub_request(:post, "https://foo.okta.com/oauth2/v1/token")
          .to_return(status: 200, body: {access_token: "access_token", id_token:}.to_json)
      end

      def id_token_events
        log_output.string.lines(chomp: true).grep(/"event":"sso_/)
      end

      def expect_completed_without_exposure
        expect(callback_result["errors"]).to be_nil
        expect(callback_result["data"]["oktaLogin"]).to match("user" => {"email" => "foo@bar.com"}, "token" => be_present)

        [authorize_result, callback_result].each { |result| expect(result.to_h.to_json).not_to include(id_token) }
        [id_token, authorize_params["nonce"], nonce, "okta-user-sub", "foo@bar.com"].each do |private_value|
          expect(log_output.string).not_to include(private_value)
        end
      end

      it "completes the login and logs the accepted token" do
        expect_completed_without_exposure
        expect(id_token_events).to eq([sso_event_log("sso_id_token_accepted", okta_integration, nonce_checked: true)])
        expect(keys_request).to have_been_requested.once
      end

      context "with a second login" do
        let(:second_authorize_result) do
          execute_graphql(query: authorize_mutation, variables: {input: {email: "foo@bar.com"}})
        end
        let(:second_authorize_params) do
          Rack::Utils.parse_query(URI.parse(second_authorize_result["data"]["oktaAuthorize"]["url"]).query)
        end
        let(:second_callback_result) do
          execute_graphql(query: mutation, variables: {input: {state: second_authorize_params["state"], code: "code"}})
        end

        it "does not request the keys again" do
          callback_result
          stub_token_response(sign_sso_id_token(claims.merge("nonce" => second_authorize_params["nonce"])))
          response = second_callback_result["data"]["oktaLogin"]

          expect(response["user"]["email"]).to eq("foo@bar.com")
          expect(response["token"]).to be_present
          expect(log_output.string.scan(/"event":"sso_id_token_accepted".*"nonce_checked":true/).size).to eq(2)
          expect(keys_request).to have_been_requested.once
        end
      end

      context "with another nonce in the ID token" do
        let(:nonce) { "another-nonce" }

        it "completes the login and logs the nonce" do
          expect_completed_without_exposure
          expect(id_token_events).to eq([sso_event_log("sso_id_token_refused", okta_integration, mode: "observed", reason: "nonce")])
        end
      end
    end
  end
end
