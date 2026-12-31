# frozen_string_literal: true

# Picks the adapter that computes taxes for a tax integration, so tax flows never branch on the provider.
module TaxProviders
  def self.for(integration)
    case integration
    when Integrations::FonoaIntegration
      FonoaAdapter.new
    else
      NangoAdapter.new
    end
  end

  # Reads the links in memory: an invoice preview builds an unsaved customer whose link is not stored.
  def self.for_customer(customer)
    integration_customer = customer.integration_customers.find(&:tax_kind?)

    self.for(integration_customer&.integration)
  end
end
