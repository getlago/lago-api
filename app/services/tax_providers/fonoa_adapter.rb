# frozen_string_literal: true

module TaxProviders
  class FonoaAdapter
    def draft(invoice:, fees: nil, reuse_tax_rates: false)
      raise NotImplementedError, "Fonoa draft taxes are not supported yet"
    end
  end
end
