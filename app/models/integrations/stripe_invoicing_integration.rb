# frozen_string_literal: true

module Integrations
  # Holds the Stripe product mappings of a Stripe connection. It stores the connection's id, which a rename keeps.
  class StripeInvoicingIntegration < BaseIntegration
    settings_accessors :payment_provider_id

    scope :for_payment_provider, ->(provider) { where("settings->>'payment_provider_id' = ?", provider.id) }

    validates :payment_provider_id, presence: true
    # A connection has one row: its code comes from the connection, and the unique index on the code holds the rule.
    validates :code, inclusion: {in: ->(integration) { [code_for(integration.payment_provider_id)] }}

    def self.code_for(payment_provider_id)
      "stripe-invoicing-#{payment_provider_id}"
    end

    def stripe_provider
      organization&.stripe_payment_providers&.find_by(id: payment_provider_id)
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
