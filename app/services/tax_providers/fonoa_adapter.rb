# frozen_string_literal: true

module TaxProviders
  class FonoaAdapter
    # reuse_tax_rates: is ignored: Fonoa is never estimated from the rates of an earlier answer.
    def draft(invoice:, fees: nil, reuse_tax_rates: false)
      Integrations::Fonoa::Taxes::CalculateService.call(invoice:, fees: fees || invoice.fees)
    end
  end
end
