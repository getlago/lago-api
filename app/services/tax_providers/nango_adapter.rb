# frozen_string_literal: true

module TaxProviders
  # Anrok and Avalara, called through Nango. Also used for a customer with no tax integration,
  # for which the draft service returns an empty result.
  class NangoAdapter
    # Takes fees: and reuse_tax_rates: like the Fonoa adapter. Forwards only the keywords given,
    # so the draft service keeps its own defaults. usage: only changes the Fonoa payload.
    def draft(invoice:, usage: nil, **)
      Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(invoice:, **)
    end
  end
end
