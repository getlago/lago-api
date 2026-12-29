# frozen_string_literal: true

# ID tokens as an identity provider signs them, and the public keys it publishes.
module SsoIdTokenHelper
  # Generated once per process, and only when a spec needs it: it is slow.
  SIGNING_KEY = Concurrent::Delay.new { OpenSSL::PKey::RSA.new(2048) }
  private_constant :SIGNING_KEY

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
end
