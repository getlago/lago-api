# frozen_string_literal: true

module ScimTokens
  class CreateService < BaseService
    Result = BaseResult[:scim_token]

    def initialize(organization:, name:, expires_at: nil)
      @organization = organization
      @name = name
      @expires_at = expires_at
      super
    end

    def call
      return result.forbidden_failure!(code: "premium_integration_missing") unless organization.scim_enabled?
      # Production manages a sandbox's members, so a sandbox gets no credential that provisions them.
      return result.forbidden_failure!(code: "sandbox_managed_by_production") if organization.sandbox?

      if expires_at.present? && expires_at <= Time.current
        return result.single_validation_failure!(field: :expires_at, error_code: "value_is_invalid")
      end

      scim_token = organization.scim_tokens.create!(name:, expires_at:)

      register_security_log(scim_token)

      result.scim_token = scim_token
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :organization, :name, :expires_at

    # Name and expiry only: the token, its secret and its digest never reach a log.
    def register_security_log(scim_token)
      Utils::SecurityLog.produce(
        organization:,
        log_type: "scim_token",
        log_event: "scim_token.created",
        resources: {name: scim_token.name, expires_at: scim_token.expires_at&.iso8601}
      )
    end
  end
end
