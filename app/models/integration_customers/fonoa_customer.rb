# frozen_string_literal: true

module IntegrationCustomers
  class FonoaCustomer < BaseCustomer
    settings_accessors :lookup_status, :lookup_validation_id

    # The tax ID check results are internal, and a Fonoa link never syncs with Fonoa.
    def public_settings
      settings.except("lookup_status", "lookup_validation_id", "sync_with_provider")
    end

    # Follows the tax identification number, as the Anrok and Avalara payloads do, until the
    # tax ID check (Lookup) decides it from lookup_status.
    def fonoa_taxable?
      customer.tax_identification_number.present?
    end

    private

    # A customer has at most one Fonoa link, so its connection code is always the integration code:
    # a code set by a caller is replaced on save.
    def set_code
      self.code = integration&.code
    end
  end
end

# == Schema Information
#
# Table name: integration_customers
# Database name: primary
#
#  id                   :uuid             not null, primary key
#  category             :enum
#  code                 :string
#  is_default           :boolean          default(FALSE), not null
#  settings             :jsonb            not null
#  type                 :string           not null
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#  customer_id          :uuid             not null
#  external_customer_id :string
#  integration_id       :uuid             not null
#  organization_id      :uuid             not null
#
# Indexes
#
#  index_integration_customers_on_customer_category_code     (customer_id,category,code) UNIQUE
#  index_integration_customers_on_customer_category_default  (customer_id,category) UNIQUE WHERE is_default
#  index_integration_customers_on_customer_id                (customer_id)
#  index_integration_customers_on_customer_id_and_type       (customer_id,type) UNIQUE
#  index_integration_customers_on_external_customer_id       (external_customer_id)
#  index_integration_customers_on_integration_id             (integration_id)
#  index_integration_customers_on_organization_id            (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (integration_id => integrations.id)
#  fk_rails_...  (organization_id => organizations.id)
#
