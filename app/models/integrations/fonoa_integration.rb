# frozen_string_literal: true

module Integrations
  class FonoaIntegration < BaseIntegration
    ENVIRONMENTS = %w[production test].freeze
    BASE_URLS = {
      "production" => "https://api.fonoa.com",
      "test" => "https://api-demo.fonoa.com"
    }.freeze

    settings_accessors :environment, :lookup_enabled
    secrets_accessors :api_key

    has_many :error_details, -> { where({error_details: {error_code: "tax_error"}}) },
      primary_key: :organization_id,
      foreign_key: :organization_id

    validates :api_key, presence: true
    validates :environment, inclusion: {in: ENVIRONMENTS}
    validate :validate_api_key_format

    # Missing means off: the setting stays unset until it is written.
    def lookup_enabled
      ActiveModel::Type::Boolean.new.cast(get_from_settings("lookup_enabled")) || false
    end

    # A sandbox always calls the demo host, so its test invoices never reach the live Fonoa API.
    def base_url
      organization.sandbox? ? BASE_URLS.fetch("test") : BASE_URLS.fetch(environment)
    end

    private

    # The key goes in an HTTP header, which cannot hold a line break or another control character.
    def validate_api_key_format
      errors.add(:api_key, "invalid_api_key") if api_key.to_s.match?(/[[:cntrl:]]/)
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
