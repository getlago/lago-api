# frozen_string_literal: true

module Auth
  # Checks the ID token of an SSO callback and logs what is wrong with it. The result is always a success: the outcome
  # says how the check ended. Each provider defines its discovery url, issuers and client id.
  class CheckSsoIdTokenService < ::BaseService
    Result = BaseResult[:outcome]

    # Counted in production: keep them the same for every provider.
    ACCEPTED_EVENT = "sso_id_token_accepted"
    REFUSED_EVENT = "sso_id_token_refused"
    CHECK_FAILED_EVENT = "sso_id_token_check_failed"

    MESSAGES = {
      ACCEPTED_EVENT => "The SSO ID token passed every check",
      REFUSED_EVENT => "The SSO ID token failed at least one check",
      CHECK_FAILED_EVENT => "The check of the SSO ID token raised an unexpected error"
    }.freeze

    ALGORITHM = "RS256"
    MAX_ID_TOKEN_BYTES = 64.kilobytes
    MAX_LOGGED_ISSUER_LENGTH = 255
    EXPIRY_LEEWAY = 60 # seconds
    # The signature can be empty: such a token is refused for its algorithm or its signature.
    ID_TOKEN_FORMAT = /\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*\z/

    def initialize(integration:, id_token:, nonce:, userinfo:)
      @integration = integration
      @id_token = id_token
      @nonce = nonce
      @userinfo = userinfo

      super
    end

    def call
      reasons = refusal_reasons

      if reasons.nil?
        result.outcome = :unavailable
      elsif reasons.empty?
        log_event(:info, ACCEPTED_EVENT, nonce_checked: nonce.present?)
        result.outcome = :accepted
      else
        log_refusal(reasons)
        result.outcome = :refused
      end

      result
    rescue => e
      # Every error, because a bug in the check must never fail a login. Only its class: the message can hold claims.
      log_event(:warn, CHECK_FAILED_EVENT, error_class: e.class.name)
      result.outcome = :errored
      result
    end

    private

    attr_reader :integration, :id_token, :nonce, :userinfo

    def discovery_url
      raise NotImplementedError
    end

    # `verifying_keys` are the keys that verified the signature.
    def issuer_accepted?(claims, verifying_keys)
      raise NotImplementedError
    end

    def client_id?(value)
      raise NotImplementedError
    end

    # One instance for the whole callback: it holds the time limit of the requests.
    def provider_keys
      @provider_keys ||= Auth::SsoProviderKeys.new(integration)
    end

    # Returns the keys with this kid, [] when there is none, or nil when the keys are unavailable.
    def signing_keys(kid)
      provider_keys.signing_keys(discovery["jwks_uri"], kid:) if discovery
    end

    def discovery
      @discovery ||= provider_keys.discovery(discovery_url)
    end

    # Returns [] for an accepted token, or nil when the keys are unavailable, which is already logged.
    def refusal_reasons
      return ["missing"] if id_token.nil? || id_token == ""
      return ["malformed"] unless well_formed?
      return ["algorithm"] unless token.header["alg"] == ALGORITHM

      kid = token.header["kid"]
      return ["unknown_key"] unless kid.is_a?(String)

      keys = signing_keys(kid)
      return if keys.nil?
      return ["unknown_key"] if keys.empty?

      verifying_keys = keys.select { |key| signed_with?(key) }

      if verifying_keys.empty?
        ["signature"]
      else
        claim_refusal_reasons(verifying_keys)
      end
    end

    # All the claims are checked, so that fixing one does not reveal another later.
    def claim_refusal_reasons(verifying_keys)
      {
        "issuer" => issuer_accepted?(claims, verifying_keys),
        "audience" => audience_accepted?,
        "expired" => !expired?,
        "nonce" => nonce_accepted?,
        "subject" => subject_accepted?
      }.reject { |_reason, accepted| accepted }.keys
    end

    def well_formed?
      id_token.is_a?(String) &&
        id_token.bytesize <= MAX_ID_TOKEN_BYTES &&
        id_token.ascii_only? &&
        id_token.match?(ID_TOKEN_FORMAT) &&
        supported_header? &&
        claims.is_a?(Hash)
    rescue JWT::DecodeError
      false
    end

    # RFC 7515 requires refusing a critical header that is not supported, and none is.
    def supported_header?
      token.header.is_a?(Hash) && !token.header.key?("crit")
    end

    def token
      @token ||= JWT::EncodedToken.new(id_token)
    end

    def claims
      token.unverified_payload
    end

    def signed_with?(key)
      token.verify_signature!(algorithm: ALGORITHM, key: JWT::JWK.new(key).verify_key)
      true
    rescue JWT::DecodeError
      false
    end

    # A token for several audiences must also name this client as the authorized party.
    def audience_accepted?
      audiences = Array.wrap(claims["aud"])
      audiences.any? { |audience| client_id?(audience) } && (audiences.size == 1 || client_id?(claims["azp"]))
    end

    def expired?
      expires_at = claims["exp"]
      !expires_at.is_a?(Numeric) || expires_at + EXPIRY_LEEWAY <= Time.current.to_i
    end

    def nonce_accepted?
      if nonce.present?
        claims["nonce"].is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(claims["nonce"], nonce)
      else
        true
      end
    end

    def subject_accepted?
      subject = claims["sub"]
      # `present?` raises on a String that is not valid UTF-8.
      subject.is_a?(String) && subject.valid_encoding? && subject.present? && subject == userinfo["sub"]
    end

    def log_refusal(reasons)
      details = {mode: "observed", reason: reasons.join(",")}
      details[:issuer] = loggable_issuer if reasons.include?("issuer")

      log_event(:warn, REFUSED_EVENT, **details)
    end

    # The issuer comes from the token: only a plain https url is logged.
    def loggable_issuer
      issuer = claims["iss"]
      return unless issuer.is_a?(String) && issuer.length <= MAX_LOGGED_ISSUER_LENGTH

      uri = URI.parse(issuer)
      issuer if uri.is_a?(URI::HTTPS) && uri.host.present? && [uri.userinfo, uri.query, uri.fragment].none?
    rescue URI::Error
      nil
    end

    # One JSON object per line, so log queries can filter on its keys.
    # Never the token, the nonce, the sub or the email.
    def log_event(level, event, **details)
      Rails.logger.public_send(level, {
        message: MESSAGES.fetch(event),
        event:,
        integration_id: integration.id,
        organization_id: integration.organization_id,
        **details
      }.to_json)
    end
  end
end
