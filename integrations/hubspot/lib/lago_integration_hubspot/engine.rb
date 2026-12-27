# frozen_string_literal: true

module LagoIntegrationHubspot
  class Engine < ::Rails::Engine
    # to_prepare runs again after a code reload, which empties the registry.
    config.to_prepare do
      Lago::Integrations.register(:hubspot) do
        model "Integrations::HubspotIntegration"
        category :crm
        transport :nango, provider_config_key: "hubspot", throttle: :hubspot

        on :invoice_finalized, handler: "Integrations::Hubspot::Invoices::CreateService"
      end
    end
  end
end
