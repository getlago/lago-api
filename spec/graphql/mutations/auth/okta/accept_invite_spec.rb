# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Auth::Okta::AcceptInvite, :premium, cache: :memory do
  let_it_be(:organization, refind: true) { create_default(:organization, premium_integrations: ["okta"]) }
  let(:invite) { create(:invite, email: "foo@bar.com", organization:) }
  let(:okta_integration) { create(:okta_integration, domain: "bar.com", organization_name: "foo", organization:) }
  let(:lago_http_client) { instance_double(LagoHttpClient::Client) }
  let(:okta_token_response) { {"access_token" => "access_token"} }
  let(:okta_userinfo_response) { {"email" => "foo@bar.com"} }
  let(:state) { SecureRandom.uuid }

  let(:mutation) do
    <<~GQL
      mutation($input: OktaAcceptInviteInput!) {
        oktaAcceptInvite(input: $input) {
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
    okta_integration

    organization.enable_okta_authentication!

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
          code: "code",
          inviteToken: invite.token
        }
      }
    )

    response = result["data"]["oktaAcceptInvite"]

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
end
