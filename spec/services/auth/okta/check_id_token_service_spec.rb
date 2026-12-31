# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::Okta::CheckIdTokenService, cache: :memory do
  include SsoIdTokenHelper

  subject(:result) { described_class.call(integration:, id_token:, nonce: state_nonce, userinfo:) }

  let(:integration) { build_stubbed(:okta_integration, settings:) }
  let(:settings) { {client_id: "client-id", domain: "foo.test", organization_name: "Foobar", host:} }
  let(:host) { "login.foo.test" }
  let(:discovery_url) { "https://login.foo.test/.well-known/openid-configuration?client_id=client-id" }
  let(:keys_url) { "https://login.foo.test/oauth2/v1/keys?client_id=client-id" }
  let(:published_issuer) { "https://login.foo.test" }
  let(:published_keys) { [sso_public_jwk(sso_signing_key, kid: "key-1")] }
  let(:discovery_response) { {status: 200, body: {issuer: published_issuer, jwks_uri: keys_url}.to_json} }
  let(:keys_response) { {status: 200, body: {keys: published_keys}.to_json} }
  let(:other_key) { OpenSSL::PKey::RSA.new(2048) }

  let(:state_nonce) { "state-nonce-value" }
  let(:userinfo) { {"sub" => "okta-user-sub", "email" => "jane@foo.test"} }
  let(:claims) do
    {
      "iss" => "https://login.foo.test",
      "aud" => "client-id",
      "exp" => 5.minutes.from_now.to_i,
      "nonce" => "state-nonce-value",
      "sub" => "okta-user-sub",
      "email" => "jane@foo.test"
    }
  end
  let(:id_token) { sign_sso_id_token(claims) }

  let(:logged_events) { [] }
  let(:discovery_request) { stub_request(:get, discovery_url).to_return(**discovery_response) }
  let(:keys_request) { stub_request(:get, keys_url).to_return(**keys_response) }

  before do
    discovery_request
    keys_request
    %i[info warn error].each do |level|
      allow(Rails.logger).to receive(level) do |message|
        logged_events << [level, message] if message.to_s.include?('"event":"sso_')
      end
    end
  end

  def expect_only_event(level, name, **fields)
    expect(logged_events).to eq([[level, sso_event_log(name, integration, **fields)]])

    private_values = ["state-nonce-value", "okta-user-sub", "jane@foo.test"]
    private_values << id_token if id_token.is_a?(String) && id_token != ""
    expect(logged_events.join).not_to include(*private_values)
  end

  def expect_accepted(nonce_checked: true)
    expect(result).to be_success
    expect(result.outcome).to eq(:accepted)
    expect_only_event(:info, "sso_id_token_accepted", nonce_checked:)
  end

  def expect_refused(reason, **fields)
    expect(result).to be_success
    expect(result.outcome).to eq(:refused)
    expect_only_event(:warn, "sso_id_token_refused", mode: "observed", reason:, **fields)
  end

  # For the headers and payloads that JWT.encode refuses to write.
  def sign_raw_segments(header, payload)
    signing_input = [header, payload].map { |segment| Base64.urlsafe_encode64(segment, padding: false) }.join(".")
    signature = Base64.urlsafe_encode64(sso_signing_key.sign("SHA256", signing_input), padding: false)
    "#{signing_input}.#{signature}"
  end

  it "accepts a valid token, with the client_id in the discovery request and the query of the jwks_uri" do
    expect_accepted
    expect(discovery_request).to have_been_requested.once
    expect(keys_request).to have_been_requested.once
  end

  context "when the state has no nonce" do
    let(:state_nonce) { nil }

    it "accepts the token and logs that the nonce was not checked" do
      expect_accepted(nonce_checked: false)
    end
  end

  context "when several published keys have the kid of the token" do
    let(:published_keys) { [sso_public_jwk(other_key, kid: "key-1"), sso_public_jwk(sso_signing_key, kid: "key-1")] }

    it "accepts a token signed by any of them" do
      expect_accepted
    end
  end

  describe "missing" do
    {"nil" => nil, "an empty string" => ""}.each do |description, value|
      context "when the token is #{description}" do
        let(:id_token) { value }

        it "refuses it without any request" do
          expect_refused("missing")
          expect(discovery_request).not_to have_been_requested
          expect(keys_request).not_to have_been_requested
        end
      end
    end
  end

  describe "malformed" do
    header = {alg: "RS256", kid: "key-1"}.to_json

    {
      "an integer" => -> { 42 },
      "a hash" => -> { {"id_token" => "value"} },
      "longer than 64 KB" => -> { sign_sso_id_token(claims.merge("groups" => "a" * 50_000)) },
      "not ASCII" => -> { "#{sign_sso_id_token(claims)}é" },
      "not valid UTF-8" => -> { "#{sign_sso_id_token(claims)}\xFF" },
      "made of two segments" => -> { sign_sso_id_token(claims).split(".").first(2).join(".") },
      "made of four segments" => -> { "#{sign_sso_id_token(claims)}.abcd" },
      "padded" => -> { "#{sign_sso_id_token(claims)}==" },
      "followed by a new line" => -> { "#{sign_sso_id_token(claims)}\n" },
      "made of segments of an impossible length" => -> { "a.a.a" },
      "one with a header that is not JSON" => -> { sign_raw_segments("header", claims.to_json) },
      "one with a header that is a JSON array" => -> { sign_raw_segments("[]", claims.to_json) },
      "one with a payload that is not JSON" => -> { sign_raw_segments(header, "payload") },
      "one with a payload that is a JSON array" => -> { sign_raw_segments(header, [claims].to_json) },
      "one with critical headers" => -> { sign_sso_id_token(claims, headers: {crit: ["exp"]}) },
      "one with null critical headers" => -> { sign_sso_id_token(claims, headers: {crit: nil}) }
    }.each do |description, token|
      context "when the token is #{description}" do
        let(:id_token) { instance_exec(&token) }

        it "refuses it without any request" do
          expect_refused("malformed")
          expect(discovery_request).not_to have_been_requested
          expect(keys_request).not_to have_been_requested
        end
      end
    end

    context "when the token is large but within 64 KB" do
      let(:id_token) { sign_sso_id_token(claims.merge("groups" => "a" * 48_000)) }

      it "accepts it" do
        expect(id_token.bytesize).to be_between(64_000, 65_536)
        expect_accepted
      end
    end
  end

  describe "algorithm" do
    {
      "not signed" => -> { sign_sso_id_token(claims, key: nil, algorithm: "none") },
      "signed with HS256 and the public key" => lambda {
        sign_sso_id_token(claims, key: sso_signing_key.public_to_pem, algorithm: "HS256")
      },
      "signed with RS384" => -> { sign_sso_id_token(claims, algorithm: "RS384") },
      "one without an algorithm" => -> { sign_raw_segments({kid: "key-1"}.to_json, claims.to_json) },
      "one with another casing of RS256" => -> { sign_raw_segments({alg: "rs256", kid: "key-1"}.to_json, claims.to_json) }
    }.each do |description, token|
      context "when the token is #{description}" do
        let(:id_token) { instance_exec(&token) }

        it "refuses it without any request" do
          expect_refused("algorithm")
          expect(discovery_request).not_to have_been_requested
          expect(keys_request).not_to have_been_requested
        end
      end
    end
  end

  describe "unknown_key" do
    {"no kid" => nil, "a kid that is not a string" => 42}.each do |description, kid|
      context "when the token has #{description}" do
        let(:id_token) { sign_sso_id_token(claims, kid:) }

        it "refuses it without any request" do
          expect_refused("unknown_key")
          expect(discovery_request).not_to have_been_requested
          expect(keys_request).not_to have_been_requested
        end
      end
    end

    context "when the provider does not publish the kid" do
      let(:id_token) { sign_sso_id_token(claims, kid: "key-2") }

      it "refuses it" do
        expect_refused("unknown_key")
        expect(keys_request).to have_been_requested
      end
    end
  end

  describe "signature" do
    context "when another key signed the token under a published kid" do
      let(:id_token) { sign_sso_id_token(claims, key: other_key) }

      it "refuses it" do
        expect_refused("signature")
      end
    end

    context "when the signature is empty" do
      let(:id_token) { "#{sign_sso_id_token(claims).rpartition(".").first}." }

      it "refuses it" do
        expect_refused("signature")
      end
    end

    context "when the published key is not valid base64url" do
      let(:published_keys) do
        [sso_public_jwk(sso_signing_key, kid: "key-1").merge("n" => "a"), sso_public_jwk(other_key, kid: "key-2")]
      end

      it "ignores the key and refuses the token" do
        expect_refused("unknown_key")
      end
    end

    context "when the header of the token carries its own key" do
      let(:id_token) do
        sign_sso_id_token(
          claims,
          key: other_key,
          headers: {
            jwk: sso_public_jwk(other_key, kid: "key-1"),
            jku: "https://keys.example.com/keys",
            x5u: "https://keys.example.com/certificate"
          }
        )
      end
      let(:header_request) { stub_request(:get, /keys\.example\.com/) }

      before { header_request }

      it "refuses it and does not use that key" do
        expect_refused("signature")
        expect(header_request).not_to have_been_requested
      end
    end

    context "when the claims are wrong too" do
      let(:id_token) { sign_sso_id_token({}, key: other_key) }

      it "gives only the signature as the reason" do
        expect_refused("signature")
      end
    end
  end

  describe "issuer" do
    context "when the host is a custom domain that issues tokens under the Okta domain" do
      let(:published_issuer) { "https://foobar.okta.com" }
      let(:claims) { super().merge("iss" => "https://foobar.okta.com") }

      it "accepts the published issuer" do
        expect_accepted
      end

      context "when the issuer of the token is the custom domain" do
        let(:claims) { super().merge("iss" => "https://login.foo.test") }

        it "refuses the token" do
          expect_refused("issuer", issuer: "https://login.foo.test")
        end
      end
    end

    context "when the host is a custom domain that issues tokens under itself" do
      let(:published_issuer) { "https://login.foo.test" }

      it "accepts the published issuer" do
        expect_accepted
      end

      context "when the issuer of the token is the Okta domain" do
        let(:claims) { super().merge("iss" => "https://foobar.okta.com") }

        it "refuses the token" do
          expect_refused("issuer", issuer: "https://foobar.okta.com")
        end
      end
    end

    context "when the organization name differs from the Okta subdomain" do
      let(:published_issuer) { "https://foobar-login.okta.com" }
      let(:claims) { super().merge("iss" => "https://foobar-login.okta.com") }

      it "accepts the published issuer" do
        expect_accepted
      end
    end

    context "when the integration has no host setting" do
      let(:host) { nil }
      let(:discovery_url) { "https://foobar.okta.com/.well-known/openid-configuration?client_id=client-id" }
      let(:keys_url) { "https://foobar.okta.com/oauth2/v1/keys?client_id=client-id" }
      let(:published_issuer) { "https://foobar.okta.com" }
      let(:claims) { super().merge("iss" => "https://foobar.okta.com") }

      it "requests the discovery of the default host" do
        expect_accepted
        expect(discovery_request).to have_been_requested.once
        expect(keys_request).to have_been_requested.once
      end
    end

    # The issuer is logged when it is safe to log.
    {
      "of another organization" => ["https://other.okta.com", "https://other.okta.com"],
      "with a path" => ["https://login.foo.test/oauth2/default", "https://login.foo.test/oauth2/default"],
      "with a trailing slash" => ["https://login.foo.test/", "https://login.foo.test/"],
      "in upper case" => ["https://LOGIN.foo.test", "https://LOGIN.foo.test"],
      "of 255 characters" => ["https://other.test/".ljust(255, "a"), "https://other.test/".ljust(255, "a")],
      "of 256 characters" => ["https://other.test/".ljust(256, "a"), nil],
      "with http" => ["http://login.foo.test", nil],
      "without a host" => ["https:login.foo.test", nil],
      "with user info" => ["https://jane@login.foo.test", nil],
      "with a query" => ["https://login.foo.test?user=jane", nil],
      "with a fragment" => ["https://login.foo.test#jane", nil],
      "that is not a url" => ["https://login foo test", nil],
      "that is not ASCII" => ["https://login.foo.test/é", nil],
      "that is an array" => [["https://login.foo.test"], nil],
      "that is null" => [nil, nil]
    }.each do |description, (issuer, logged_issuer)|
      context "when the token has an issuer #{description}" do
        let(:claims) { super().merge("iss" => issuer) }

        it "refuses it" do
          expect_refused("issuer", issuer: logged_issuer)
        end
      end
    end

    context "when the token has no issuer" do
      let(:claims) { super().except("iss") }

      it "refuses it" do
        expect_refused("issuer", issuer: nil)
      end
    end
  end

  describe "audience" do
    context "when the token has one audience and another authorized party" do
      let(:claims) { super().merge("aud" => "client-id", "azp" => "other-client") }

      it "accepts the token" do
        expect_accepted
      end
    end

    context "when the audience is an array of only the client id" do
      let(:claims) { super().merge("aud" => ["client-id"]) }

      it "accepts the token without an authorized party" do
        expect_accepted
      end
    end

    context "when the audience is an array of several clients" do
      let(:claims) { super().merge("aud" => ["other-client", "client-id"], "azp" => "client-id") }

      it "accepts the token when the client id is the authorized party" do
        expect_accepted
      end

      {
        "missing" => nil,
        "another client" => "other-client",
        "the client id in another casing" => "Client-Id",
        "not a string" => ["client-id"]
      }.each do |description, authorized_party|
        context "when the authorized party is #{description}" do
          let(:claims) { super().merge("azp" => authorized_party).compact }

          it "refuses the token" do
            expect_refused("audience")
          end
        end
      end
    end

    context "when the client id is only the authorized party" do
      let(:claims) { super().merge("aud" => ["other-client", "third-client"], "azp" => "client-id") }

      it "refuses the token" do
        expect_refused("audience")
      end
    end

    {
      "another client" => "other-client",
      "the client id in another casing" => "Client-Id",
      "a text that contains the client id" => "client-id-2",
      "an array without the client id" => ["other-client"],
      "a hash" => {"client-id" => "client-id"},
      "null" => nil
    }.each do |description, audience|
      context "when the audience is #{description}" do
        let(:claims) { super().merge("aud" => audience) }

        it "refuses the token" do
          expect_refused("audience")
        end
      end
    end
  end

  describe "expired" do
    around { |example| freeze_time { example.run } }

    context "when the token expired 59 seconds ago" do
      let(:claims) { super().merge("exp" => 59.seconds.ago.to_i) }

      it "accepts it" do
        expect_accepted
      end
    end

    context "when the token expired 60 seconds ago" do
      let(:claims) { super().merge("exp" => 60.seconds.ago.to_i) }

      it "refuses it" do
        expect_refused("expired")
      end
    end

    context "when the token has no expiry" do
      let(:claims) { super().except("exp") }

      it "refuses it" do
        expect_refused("expired")
      end
    end

    context "when the expiry is not a number" do
      let(:id_token) do
        sign_raw_segments({alg: "RS256", kid: "key-1"}.to_json, claims.merge("exp" => 5.minutes.from_now.to_i.to_s).to_json)
      end

      it "refuses it" do
        expect_refused("expired")
      end
    end
  end

  describe "nonce" do
    {"different" => "other-nonce", "null" => nil, "not a string" => ["state-nonce-value"]}.each do |description, nonce|
      context "when the nonce of the token is #{description}" do
        let(:claims) { super().merge("nonce" => nonce) }

        it "refuses it" do
          expect_refused("nonce")
        end
      end
    end

    context "when the token has no nonce" do
      let(:claims) { super().except("nonce") }

      it "refuses it" do
        expect_refused("nonce")
      end
    end
  end

  describe "subject" do
    {"different" => "other-sub", "null" => nil, "blank" => " ", "not a string" => 42}.each do |description, sub|
      context "when the sub of the token is #{description}" do
        let(:claims) { super().merge("sub" => sub) }

        it "refuses it" do
          expect_refused("subject")
        end
      end

      context "when the sub of the userinfo is #{description}" do
        let(:userinfo) { super().merge("sub" => sub) }

        it "refuses the token" do
          expect_refused("subject")
        end
      end

      next if description == "different"

      context "when both subs are #{description}" do
        let(:claims) { super().merge("sub" => sub) }
        let(:userinfo) { super().merge("sub" => sub) }

        it "refuses the token" do
          expect_refused("subject")
        end
      end
    end

    context "when the token and the userinfo have no sub" do
      let(:claims) { super().except("sub") }
      let(:userinfo) { super().except("sub") }

      it "refuses the token" do
        expect_refused("subject")
      end
    end
  end

  context "when several claims are wrong" do
    let(:claims) do
      {"iss" => "https://other.okta.com", "aud" => "other", "exp" => 1.hour.ago.to_i, "nonce" => "other", "sub" => "other"}
    end

    it "gives all the reasons in order" do
      expect_refused("issuer,audience,expired,nonce,subject", issuer: "https://other.okta.com")
    end

    context "when the state has no nonce" do
      let(:state_nonce) { nil }

      it "skips only the nonce" do
        expect_refused("issuer,audience,expired,subject", issuer: "https://other.okta.com")
      end
    end
  end

  context "when claims are not valid UTF-8" do
    let(:userinfo) { super().merge("sub" => "\xFF") }
    let(:id_token) do
      payload = claims.merge("iss" => "https://login.foo.test/INVALID", "nonce" => "INVALID", "sub" => "INVALID").to_json
      sign_raw_segments({alg: "RS256", kid: "key-1"}.to_json, payload.b.gsub("INVALID", "\xFF".b))
    end

    it "gives the reasons like for any other wrong value" do
      expect_refused("issuer,nonce,subject", issuer: nil)
    end
  end

  context "when the client id has characters that are not safe in a url" do
    let(:settings) { super().merge(client_id: "client id&x=1") }
    let(:discovery_url) { "https://login.foo.test/.well-known/openid-configuration?client_id=client+id%26x%3D1" }
    let(:claims) { super().merge("aud" => "client id&x=1") }

    it "encodes it in the discovery request" do
      expect_accepted
      expect(discovery_request).to have_been_requested.once
    end
  end

  context "when the discovery is unavailable" do
    let(:discovery_response) { {status: 503, body: {email: "jane@foo.test"}.to_json} }

    it "logs only the failed request and does not request the keys" do
      expect(result).to be_success
      expect(result.outcome).to eq(:unavailable)
      expect_only_event(
        :warn,
        "sso_provider_request_failed",
        endpoint: "discovery",
        status: "503",
        provider_error_code: nil,
        error_class: nil
      )
      expect(discovery_request).to have_been_requested.once
      expect(keys_request).not_to have_been_requested
    end
  end

  context "when the keys are unavailable" do
    let(:keys_response) { {status: 503, body: {email: "jane@foo.test"}.to_json} }

    it "logs only the failed request" do
      expect(result).to be_success
      expect(result.outcome).to eq(:unavailable)
      expect_only_event(
        :warn,
        "sso_provider_request_failed",
        endpoint: "keys",
        status: "503",
        provider_error_code: nil,
        error_class: nil
      )
    end
  end

  context "when a check raises an unexpected error" do
    before { allow(Auth::SsoProviderKeys).to receive(:new).and_raise(ArgumentError, "jane@foo.test") }

    it "logs only the class of the error" do
      expect(result).to be_success
      expect(result.outcome).to eq(:errored)
      expect_only_event(:warn, "sso_id_token_check_failed", error_class: "ArgumentError")
    end
  end
end
