# frozen_string_literal: true

module TaxProviders
  # Anrok and Avalara, called through Nango. Also used for a customer with no tax integration,
  # for which the draft service returns an empty result.
  class NangoAdapter
    def draft(invoice:, fees: nil, reuse_tax_rates: false)
      Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(invoice:, fees:, reuse_tax_rates:)
    end
  end
end
