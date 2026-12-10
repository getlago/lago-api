# frozen_string_literal: true

module Auth
  # Shared by the Okta and Entra ID services, which define `sso_integration`, `sso_login_method` and `find_user`.
  module SsoIntegrationChecks
    private

    # The cached SSO state is either a bare email (old shape) or a JSON object with an "email" key (new shape).
    # Returns nil when no usable email is found. Never logs or raises with the value, which holds the email.
    def sso_state_email(value)
      return unless value.is_a?(String)

      parsed = begin
        JSON.parse(value)
      rescue JSON::ParserError
        nil
      end

      email = parsed.is_a?(Hash) ? parsed["email"] : value
      if email.is_a?(String) && email.present?
        email
      end
    end

    # True when the bare email written to the state is read back unchanged, so a JSON-shaped value the dual read
    # would misread is refused, and every other value accepted today still is. A blank email cannot be JSON-shaped
    # and keeps failing on the later checks as before. Never raises.
    def sso_state_round_trips?(email)
      email.blank? || sso_state_email(email) == email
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
        membership = result.user.memberships.find_or_create_by!(organization_id: organization.id)
        next unless membership.previously_new_record?

        Memberships::SyncSandboxService.call!(organization:, user: result.user, actor: result.user)
      end
    end
  end
end
