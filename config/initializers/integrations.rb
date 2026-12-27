# frozen_string_literal: true

# Integrations that are not moved to their own engine yet. Their events still run the job of the
# previous structure, so their behaviour does not change.
Rails.application.config.to_prepare do
  {netsuite: "Integrations::NetsuiteIntegration", quickbooks: "Integrations::QuickbooksIntegration"}.each do |name, model_name|
    Lago::Integrations.register(name) do
      model model_name
      category :accounting

      on :invoice_finalized,
        legacy_job: "Integrations::Aggregator::Invoices::CreateJob",
        skip_if: ->(invoice) { invoice.product_catalog? }
    end
  end
end
