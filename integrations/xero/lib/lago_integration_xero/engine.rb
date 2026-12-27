# frozen_string_literal: true

module LagoIntegrationXero
  class Engine < ::Rails::Engine
    # to_prepare runs again after a code reload, which empties the registry.
    config.to_prepare do
      Lago::Integrations.register(:xero) do
        model "Integrations::XeroIntegration"
        category :accounting
        transport :nango, provider_config_key: "xero", throttle: :xero

        on :invoice_finalized,
          handler: "Integrations::Xero::Invoices::CreateService",
          skip_if: ->(invoice) { invoice.product_catalog? }
      end
    end
  end
end
