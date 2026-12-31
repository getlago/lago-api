# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::EntraId::CheckIdTokenService, cache: :memory do
  include SsoIdTokenHelper

  subject(:result) { check_id_token }

  let(:integration) { build_stubbed(:entra_id_integration, settings: {client_id:, domain: "foo.test", tenant_id:, host:}) }
  let(:client_id) { "0a1b2c3d-1111-4222-8333-abcdefabcdef" }
  let(:tenant_id) { "11111111-2222-4333-8444-555555555555" }
  let(:host) { nil }
  let(:user_tenant_id) { "11111111-2222-4333-8444-555555555555" }

  let(:discovery_url) do
    "https://login.microsoftonline.com/#{tenant_id}/v2.0/.well-known/openid-configuration?appid=#{client_id}"
  end
  let(:keys_url) { "https://login.microsoftonline.com/#{tenant_id}/discovery/v2.0/keys?appid=#{client_id}" }
  let(:published_issuer) { "https://login.microsoftonline.com/11111111-2222-4333-8444-555555555555/v2.0" }
  let(:published_keys) { [sso_public_jwk(sso_signing_key, kid: "key-1")] }
  let(:discovery_response) { {status: 200, body: {issuer: published_issuer, jwks_uri: keys_url}.to_json} }
  let(:keys_response) { {status: 200, body: {keys: published_keys}.to_json} }
  let(:discovery_request) { stub_request(:get, discovery_url).to_return(**discovery_response) }
  let(:keys_request) { stub_request(:get, keys_url).to_return(**keys_response) }

  let(:userinfo) { {"sub" => "entra-user-sub", "email" => "jane@foo.test"} }
  let(:claims) do
    {
      "iss" => "https://login.microsoftonline.com/11111111-2222-4333-8444-555555555555/v2.0",
      "tid" => user_tenant_id,
      "aud" => client_id,
      "exp" => 5.minutes.from_now.to_i,
      "nonce" => "state-nonce-value",
      "sub" => "entra-user-sub",
      "email" => "jane@foo.test"
    }
  end
  let(:id_token) { sign_sso_id_token(claims) }
  let(:logged_events) { [] }

  before do
    discovery_request
    keys_request
    %i[info warn error].each do |level|
      allow(Rails.logger).to receive(level) do |message|
        logged_events << [level, message] if message.to_s.include?('"event":"sso_')
      end
    end
  end

  def check_id_token
    described_class.call(integration:, id_token:, nonce: "state-nonce-value", userinfo:)
  end

  def expect_only_event(level, name, **fields)
    expect(logged_events).to eq([[level, sso_event_log(name, integration, **fields)]])
    expect(logged_events.join).not_to include("state-nonce-value", "entra-user-sub", "jane@foo.test", id_token)
  end

  def expect_accepted
    expect(result).to be_success
    expect(result.outcome).to eq(:accepted)
    expect_only_event(:info, "sso_id_token_accepted", nonce_checked: true)
  end

  def expect_refused(reason, **fields)
    expect(result).to be_success
    expect(result.outcome).to eq(:refused)
    expect_only_event(:warn, "sso_id_token_refused", mode: "observed", reason:, **fields)
  end

  def expect_unavailable(endpoint, status: nil, error_class: nil)
    expect(result).to be_success
    expect(result.outcome).to eq(:unavailable)
    expect_only_event(
      :warn,
      "sso_provider_request_failed",
      endpoint:,
      status:,
      provider_error_code: nil,
      error_class:
    )
  end

  it "accepts a valid token, with the appid in the discovery request and the query of the jwks_uri" do
    expect_accepted
    expect(discovery_request).to have_been_requested.once
    expect(keys_request).to have_been_requested.once
  end

  it "makes no request for a second check within the cache time" do
    2.times { expect(check_id_token.outcome).to eq(:accepted) }

    expect(discovery_request).to have_been_requested.once
    expect(keys_request).to have_been_requested.once
  end

  context "when the tenant is a domain name" do
    let(:tenant_id) { "foo.onmicrosoft.com" }

    it "requests the discovery of that domain and accepts the issuer it publishes" do
      expect_accepted
      expect(discovery_request).to have_been_requested.once
    end
  end

  context "when the integration has its own host" do
    let(:host) { "login.foo.test" }
    let(:discovery_url) { "https://login.foo.test/#{tenant_id}/v2.0/.well-known/openid-configuration?appid=#{client_id}" }

    it "requests the discovery of that host" do
      expect_accepted
      expect(discovery_request).to have_been_requested.once
    end
  end

  context "when the client id has characters reserved in a url" do
    let(:client_id) { "client&id=1" }
    let(:discovery_url) do
      "https://login.microsoftonline.com/#{tenant_id}/v2.0/.well-known/openid-configuration?appid=client%26id%3D1"
    end
    let(:keys_url) { "https://login.microsoftonline.com/keys" }

    it "encodes it in the discovery request" do
      expect_accepted
      expect(discovery_request).to have_been_requested.once
    end
  end

  describe "issuer" do
    context "when the token has another issuer" do
      let(:claims) { super().merge("iss" => "https://login.microsoftonline.com/other/v2.0") }

      it "refuses it and logs the received issuer" do
        expect_refused("issuer", issuer: "https://login.microsoftonline.com/other/v2.0")
      end
    end

    context "when the published issuer has no placeholder and the token has no tid" do
      let(:claims) { super().except("tid") }

      it "accepts the token" do
        expect_accepted
      end
    end

    context "with a shared tenant" do
      let(:tenant_id) { "common" }
      let(:published_issuer) { "https://login.microsoftonline.com/{tenantid}/v2.0" }

      it "accepts the issuer of the tenant of the token" do
        expect_accepted
      end

      {
        "missing" => nil,
        "a domain name" => "foo.onmicrosoft.com",
        "a GUID followed by a new line" => "11111111-2222-4333-8444-555555555555\n",
        "not a string" => ["11111111-2222-4333-8444-555555555555"]
      }.each do |description, tid|
        context "when the tid is #{description}" do
          let(:issuer) { "https://login.microsoftonline.com/#{tid}/v2.0" }
          let(:claims) { super().merge("tid" => tid, "iss" => issuer).compact }

          it "refuses the token" do
            expect(result.outcome).to eq(:refused)
            expect(logged_events.sole.last).to include('"event":"sso_id_token_refused"', '"reason":"issuer"')
          end
        end
      end

      context "when the tid is not valid UTF-8" do
        let(:id_token) do
          segments = [{alg: "RS256", kid: "key-1"}.to_json, claims.merge("tid" => "INVALID").to_json.b.sub("INVALID", "\xFF".b)]
          signing_input = segments.map { |segment| Base64.urlsafe_encode64(segment, padding: false) }.join(".")
          signature = Base64.urlsafe_encode64(sso_signing_key.sign("SHA256", signing_input), padding: false)
          "#{signing_input}.#{signature}"
        end

        it "refuses the token" do
          expect_refused("issuer", issuer: claims["iss"])
        end
      end

      context "when the tid is the one of another tenant" do
        let(:user_tenant_id) { "99999999-2222-4333-8444-555555555555" }

        it "refuses the token" do
          expect_refused("issuer", issuer: claims["iss"])
        end
      end

      context "when the token has no issuer and no tid" do
        let(:claims) { super().except("iss", "tid") }

        it "refuses it" do
          expect_refused("issuer", issuer: nil)
        end
      end
    end
  end

  describe "issuer of the signing key" do
    let(:published_keys) { [sso_public_jwk(sso_signing_key, kid: "key-1", issuer: key_issuer)] }

    {
      "null" => nil,
      "a template" => "https://login.microsoftonline.com/{tenantid}/v2.0",
      "the issuer of the token" => "https://login.microsoftonline.com/11111111-2222-4333-8444-555555555555/v2.0"
    }.each do |description, issuer|
      context "when it is #{description}" do
        let(:key_issuer) { issuer }

        it "accepts the token" do
          expect_accepted
        end
      end
    end

    {
      "another issuer" => "https://login.microsoftonline.com/99999999-2222-4333-8444-555555555555/v2.0",
      "blank" => "",
      "not a string" => 42
    }.each do |description, issuer|
      context "when it is #{description}" do
        let(:key_issuer) { issuer }

        it "refuses the token" do
          expect_refused("issuer", issuer: claims["iss"])
        end
      end
    end

    context "when the same key is published for several issuers" do
      let(:published_keys) do
        ["https://login.microsoftonline.com/other/v2.0", claims["iss"]].map do |issuer|
          sso_public_jwk(sso_signing_key, kid: "key-1", issuer:)
        end
      end

      it "accepts the token when one of them matches" do
        expect_accepted
      end
    end

    context "when only a key that did not sign the token has a matching issuer" do
      let(:published_keys) do
        [
          sso_public_jwk(sso_signing_key, kid: "key-1", issuer: "https://login.microsoftonline.com/other/v2.0"),
          sso_public_jwk(OpenSSL::PKey::RSA.new(2048), kid: "key-1", issuer: claims["iss"])
        ]
      end

      it "refuses the token" do
        expect_refused("issuer", issuer: claims["iss"])
      end
    end
  end

  describe "audience" do
    {
      "the client id in another casing" => "0A1B2C3D-1111-4222-8333-ABCDEFABCDEF",
      "an array of only the client id" => ["0a1b2c3d-1111-4222-8333-abcdefabcdef"]
    }.each do |description, audience|
      context "when it is #{description}" do
        let(:claims) { super().merge("aud" => audience) }

        it "accepts the token" do
          expect_accepted
        end
      end
    end

    {
      "another client" => "99999999-1111-4222-8333-abcdefabcdef",
      "an array without the client id" => ["other-client"],
      "a hash" => {"0a1b2c3d-1111-4222-8333-abcdefabcdef" => "0a1b2c3d-1111-4222-8333-abcdefabcdef"},
      "null" => nil
    }.each do |description, audience|
      context "when it is #{description}" do
        let(:claims) { super().merge("aud" => audience) }

        it "refuses the token" do
          expect_refused("audience")
        end
      end
    end

    context "when the token has one audience and another authorized party" do
      let(:claims) { super().merge("aud" => "0a1b2c3d-1111-4222-8333-abcdefabcdef", "azp" => "other-client") }

      it "accepts the token" do
        expect_accepted
      end
    end

    context "when it is an array of several values" do
      let(:claims) { super().merge("aud" => [42, "other-client", "0a1b2c3d-1111-4222-8333-abcdefabcdef"], "azp" => authorized_party) }

      {
        "the client id" => "0a1b2c3d-1111-4222-8333-abcdefabcdef",
        "the client id in another casing" => "0A1B2C3D-1111-4222-8333-ABCDEFABCDEF"
      }.each do |description, authorized_party|
        context "when the authorized party is #{description}" do
          let(:authorized_party) { authorized_party }

          it "accepts the token" do
            expect_accepted
          end
        end
      end

      {
        "null" => nil,
        "another client" => "other-client",
        "not a string" => ["0a1b2c3d-1111-4222-8333-abcdefabcdef"]
      }.each do |description, authorized_party|
        context "when the authorized party is #{description}" do
          let(:authorized_party) { authorized_party }

          it "refuses the token" do
            expect_refused("audience")
          end
        end
      end
    end

    context "when it is not valid UTF-8" do
      let(:id_token) do
        segments = [{alg: "RS256", kid: "key-1"}.to_json, claims.merge("aud" => "INVALID").to_json.b.sub("INVALID", "\xFF".b)]
        signing_input = segments.map { |segment| Base64.urlsafe_encode64(segment, padding: false) }.join(".")
        signature = Base64.urlsafe_encode64(sso_signing_key.sign("SHA256", signing_input), padding: false)
        "#{signing_input}.#{signature}"
      end

      it "refuses the token" do
        expect_refused("audience")
      end
    end
  end

  context "when another key signed the token under a published kid" do
    let(:id_token) { sign_sso_id_token(claims, key: OpenSSL::PKey::RSA.new(2048)) }

    it "refuses it" do
      expect_refused("signature")
    end
  end

  context "when several claims are wrong" do
    let(:claims) do
      {"iss" => "https://other.example.com", "aud" => "other", "exp" => 1.hour.ago.to_i, "nonce" => "other", "sub" => "other"}
    end

    it "gives all the reasons in order" do
      expect_refused("issuer,audience,expired,nonce,subject", issuer: "https://other.example.com")
    end
  end

  context "when the discovery is unavailable" do
    let(:discovery_response) { {status: 503, body: {email: "jane@foo.test"}.to_json} }

    it "logs only that failure and does not request the keys" do
      expect_unavailable("discovery", status: "503")
      expect(discovery_request).to have_been_requested.once
      expect(keys_request).not_to have_been_requested
    end
  end

  context "when the jwks_uri is not https" do
    let(:keys_url) { "http://login.microsoftonline.com/keys" }

    it "refuses the discovery document and does not request the keys" do
      expect_unavailable("discovery", error_class: "LagoHttpClient::BlockedAddressError")
      expect(keys_request).not_to have_been_requested
    end
  end

  context "when the keys are unavailable" do
    let(:keys_response) { {status: 503, body: {email: "jane@foo.test"}.to_json} }

    it "logs only that failure" do
      expect_unavailable("keys", status: "503")
    end
  end

  context "when the discovery and the keys together exceed the time limit" do
    let(:discovery_request) do
      stub_request(:get, discovery_url).to_return do
        sleep(0.4)
        discovery_response
      end
    end
    let(:keys_request) do
      stub_request(:get, keys_url).to_return do
        sleep(0.5)
        keys_response
      end
    end

    before { stub_const("Auth::SsoProviderKeys::REQUESTS_TIME_LIMIT", 0.6) }

    it "abandons the keys request at the limit" do
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect_unavailable("keys", error_class: "Timeout::Error")

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be_between(0.6, 10)
    end
  end
end
