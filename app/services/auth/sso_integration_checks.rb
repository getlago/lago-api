# frozen_string_literal: true

module Auth
  # Shared by the Okta and Entra ID services, which define `sso_integration`, `sso_login_method` and `find_user`.
  module SsoIntegrationChecks
    # The lower-case hex SHA-256 of a secret that the front generates and keeps in the browser.
    SSO_STATE_SECRET_HASH_FORMAT = /\A[0-9a-f]{64}\z/
    SSO_STATE_SECRET_MAX_LENGTH = 128

    private

    # Set by `consume_sso_state` when the state holds a PKCE verifier. Kept off `result`, as it is a secret.
    attr_reader :sso_code_verifier

    # Set by `consume_sso_state` when the state holds a nonce: the one sent in the authorize url of this login.
    attr_reader :sso_nonce

    # Set by `consume_sso_state` when the state holds the id of the integration it was issued for.
    attr_reader :sso_state_integration_id

    # Set by `consume_sso_state` when the state holds the hash of a secret: any value but nil requires that secret.
    # Kept off `result`, so it is never returned.
    attr_reader :sso_state_secret_hash

    # Whether the state has the format issued by the authorize services. The encoding comes first: matching a
    # string with an invalid one raises.
    def valid_state_format?
      state.is_a?(String) && state.valid_encoding? && state.match?(Regex::UUID)
    end

    # Caches the state that `consume_sso_state` reads, and returns the PKCE params and the nonce of the authorize url.
    # The url carries the S256 challenge of RFC 7636, so the provider can check the verifier later. The verifier is
    # a secret: it stays out of the url and of `result`. The provider copies the nonce into the ID token.
    # The state holds the hash of the state secret only when authorize received one.
    def issue_sso_state(state, email:, state_secret_hash: nil)
      code_verifier = SecureRandom.urlsafe_base64(32)
      nonce = SecureRandom.urlsafe_base64(32)
      Rails.cache.write(
        state,
        {
          "email" => email,
          "integration_id" => sso_integration.id,
          "code_verifier" => code_verifier,
          "nonce" => nonce,
          "state_secret_hash" => state_secret_hash
        }.compact,
        expires_in: 90.seconds
      )

      {
        code_challenge: Base64.urlsafe_encode64(OpenSSL::Digest::SHA256.digest(code_verifier), padding: false),
        code_challenge_method: "S256",
        nonce:
      }
    end

    # Two callbacks can read the same state, but only one deletes it: the delete decides which one continues.
    # Returns the email of the state, or nil when it was already consumed or holds no usable email.
    def consume_sso_state(state)
      value = Rails.cache.read(state)
      return unless Rails.cache.delete(state) == true

      code_verifier = value["code_verifier"] if value.is_a?(Hash)
      @sso_code_verifier = code_verifier.presence if code_verifier.is_a?(String)

      nonce = value["nonce"] if value.is_a?(Hash)
      @sso_nonce = nonce.presence if nonce.is_a?(String)

      @sso_state_integration_id = value["integration_id"] if value.is_a?(Hash)
      @sso_state_secret_hash = value["state_secret_hash"] if value.is_a?(Hash)

      sso_state_email(value)
    end

    # The callback finds the integration again from the email: it must be the one that authorize used. A state
    # written by an older version has no integration id.
    def sso_state_issued_for?(integration)
      sso_state_integration_id.nil? || sso_state_integration_id == integration.id
    end

    # The cached SSO state is either a bare email String (old shape) or a Hash with an "email" key (new shape).
    # Returns nil when no usable email is found. Never logs or raises with the value, which holds the email.
    def sso_state_email(value)
      email = value.is_a?(Hash) ? value["email"] : value
      email if email.is_a?(String) && email.present?
    end

    # Only nil means that no hash was sent: an empty String is malformed.
    def valid_sso_state_secret_hash?(state_secret_hash)
      return true if state_secret_hash.nil?

      state_secret_hash.valid_encoding? && state_secret_hash.match?(SSO_STATE_SECRET_HASH_FORMAT)
    end

    # A secret received for a state without a hash is ignored.
    def sso_state_secret_matches?(state_secret)
      if sso_state_secret_hash.nil?
        true
      elsif !state_secret.nil? && state_secret.length.between?(1, SSO_STATE_SECRET_MAX_LENGTH)
        ActiveSupport::SecurityUtils.secure_compare(
          OpenSSL::Digest::SHA256.hexdigest(state_secret),
          sso_state_secret_hash
        )
      else
        false
      end
    end

    # Ties the session to the organization and identity provider that authenticated the user.
    def sso_token_claims
      {
        sso_organization_id: sso_integration.organization_id,
        sso_issuer: sso_integration.sso_issuer
      }
    end

    # NOTE: The identity provider of an integration is chosen by its organization, so it only
    #       vouches for the users of the organizations that accept its sessions. An existing user
    #       joins another one through an invite accepted with a login that organization trusts.
    def user_trusted_by_integration?(user)
      user.nil? ||
        user.previously_new_record? ||
        sso_cross_organization_sessions? ||
        user.active_organizations.includes(:integrations).any? do
          it.accessible_by_session?(login_method: sso_login_method, **sso_token_claims)
        end
    end

    def integration_organization_allows_login_method?
      sso_integration.organization.authentication_methods.include?(sso_login_method) ||
        sso_cross_organization_sessions?
    end

    def sso_cross_organization_sessions?
      sso_integration.organization.feature_flag_enabled?(:sso_cross_organization_sessions)
    end

    def login_method_not_authorized_failure
      result.single_validation_failure!(error_code: "login_method_not_authorized", field: sso_login_method)
    end

    # Checked before the user is created, so a refused sign-in leaves no user behind. The membership write checks
    # again under the lock.
    def sandbox_refuses_new_member?
      organization = sso_integration.organization
      return false unless organization.sandbox?

      user = find_user
      user.nil? || !user.memberships.exists?(organization_id: organization.id)
    end

    # A membership of any status is kept as is, so a revoked member is not added back.
    def find_or_create_membership
      organization = sso_integration.organization
      return if result.user.memberships.exists?(organization_id: organization.id)

      ActiveRecord::Base.transaction do
        Organizations::SandboxLockService.call!(organization:)
        result.user.memberships.find_or_create_by!(organization_id: organization.id)
      end
    end
  end
end
