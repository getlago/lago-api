# frozen_string_literal: true

# ID tokens as an identity provider signs them, and the public keys it publishes.
module SsoIdTokenHelper
  # Generated once per process, and only when a spec needs it: it is slow.
  SIGNING_KEY = Concurrent::Delay.new { OpenSSL::PKey::RSA.new(2048) }
  SSO_EVENT_MESSAGES = {
    "sso_provider_request_failed" => "The request to the SSO provider failed",
    "sso_id_token_accepted" => "The SSO ID token passed every check",
    "sso_id_token_refused" => "The SSO ID token failed at least one check",
    "sso_id_token_check_failed" => "The check of the SSO ID token raised an unexpected error"
  }.freeze
  private_constant :SIGNING_KEY, :SSO_EVENT_MESSAGES

  def sso_signing_key
    SIGNING_KEY.value!
  end

  def sso_public_jwk(key, kid:, **extra_fields)
    JWT::JWK.new(key.public_key, {kid:}).export.merge(use: "sig", **extra_fields).deep_stringify_keys
  end

  # `kid: nil` leaves the kid out of the header.
  def sign_sso_id_token(claims, key: sso_signing_key, kid: "key-1", algorithm: "RS256", headers: {})
    JWT.encode(claims, key, algorithm, {kid:}.compact.merge(headers))
  end

  # The line that an SSO event writes to the logs.
  def sso_event_log(event, integration, **fields)
    {
      message: SSO_EVENT_MESSAGES.fetch(event),
      event:,
      integration_id: integration.id,
      organization_id: integration.organization_id,
      **fields
    }.to_json
  end
end
