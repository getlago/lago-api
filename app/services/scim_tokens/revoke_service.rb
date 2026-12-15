# frozen_string_literal: true

module ScimTokens
  class RevokeService < BaseService
    Result = BaseResult[:scim_token]

    def initialize(scim_token:)
      @scim_token = scim_token
      super
    end

    # No premium check, so a token stays revocable after the integration is removed.
    def call
      return result.not_found_failure!(resource: "scim_token") unless scim_token

      # Locked and checked again, so two concurrent revokes discard the token and log it once.
      revoked = scim_token.with_lock do
        next false if scim_token.discarded?

        scim_token.discard!
      end
      return result.not_found_failure!(resource: "scim_token") unless revoked

      register_security_log

      result.scim_token = scim_token
      result
    end

    private

    attr_reader :scim_token

    def register_security_log
      Utils::SecurityLog.produce(
        organization: scim_token.organization,
        log_type: "scim_token",
        log_event: "scim_token.deleted",
        resources: {name: scim_token.name, expires_at: scim_token.expires_at&.iso8601}
      )
    end
  end
end
