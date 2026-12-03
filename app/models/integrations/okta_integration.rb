# frozen_string_literal: true

module Integrations
  class OktaIntegration < BaseIntegration
    validates :client_secret, :client_id, :domain, :organization_name, presence: true
    validate :validate_domain_uniqueness
    validate :validate_host_format, if: -> { setting_changed?("host") }
    validate :validate_organization_name_format, if: :default_host_changed?

    settings_accessors :client_id, :domain, :organization_name, :host
    secrets_accessors :client_secret

    # A bare hostname: the token and userinfo URLs are built by appending a path to it. Also checks
    # `organization_name`, from which the default host is built.
    HOST_FORMAT = /\A[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?\z/i

    def host
      get_from_settings("host").presence || "#{organization_name.downcase}.okta.com"
    end

    # The Okta org that answers the token request built from `host`. A session it issues can
    # open another organization only if that organization's integration has the same issuer.
    def sso_issuer
      host.downcase
    end

    private

    def validate_domain_uniqueness
      return if domain.blank?

      okta_integration = ::Integrations::OktaIntegration
        .where("settings->>'domain' IS NOT NULL")
        .where("settings->>'domain' = ?", domain)
        .where.not(id:)
        .exists?

      errors.add(:domain, "domain_not_unique") if okta_integration
    end

    def validate_host_format
      errors.add(:host, "host_invalid") unless valid_hostname?(get_from_settings("host"))
    end

    def validate_organization_name_format
      errors.add(:organization_name, "organization_name_invalid") unless valid_hostname?(organization_name)
    end

    def valid_hostname?(value)
      value.blank? || value.match?(HOST_FORMAT)
    end

    def default_host_changed?
      get_from_settings("host").blank? && (setting_changed?("host") || setting_changed?("organization_name"))
    end

    # Existing integrations keep saving unrelated changes until the setting is edited.
    def setting_changed?(key)
      get_from_settings(key) != stored_setting(key)
    end

    def stored_setting(key)
      stored_settings = settings_in_database
      stored_settings = JSON.parse(stored_settings) if stored_settings.is_a?(String)
      (stored_settings || {})[key]
    end
  end
end

# == Schema Information
#
# Table name: integrations
# Database name: primary
#
#  id              :uuid             not null, primary key
#  code            :string           not null
#  name            :string           not null
#  secrets         :string
#  settings        :jsonb            not null
#  type            :string           not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_integrations_on_code_and_organization_id                 (code,organization_id) UNIQUE
#  index_integrations_on_organization_id                          (organization_id)
#  index_integrations_on_organization_id_and_quickbooks_realm_id  (organization_id, ((settings ->> 'realm_id'::text))) UNIQUE WHERE (((type)::text = 'Integrations::QuickbooksIntegration'::text) AND ((settings ->> 'realm_id'::text) IS NOT NULL))
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
