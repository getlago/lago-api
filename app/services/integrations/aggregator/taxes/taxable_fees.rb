# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      # Selects the fees sent to a tax provider, the same way for every provider. The including class responds to `fees`.
      module TaxableFees
        private

        # NOTE: A fee with no taxable base incurs no tax, so it is left out of the request to
        #       keep the payload under the provider line-item limit (Anrok and Avalara reject
        #       payloads above 1200 items, Fonoa above 100). Excluded fees are absent from the
        #       response and keep their zero taxes. The invoice itself is still reported even when
        #       nothing on it is taxable, so one fee stands in for it rather than sending an empty
        #       array, which Anrok and Avalara reject.
        def taxable_fees
          @taxable_fees ||= ordered_fees.select(&:taxable?).presence || Array(ordered_fees.first)
        end

        # Persisted fees keep the same order across reporting attempts, including ties
        # in created_at. Unsaved preview and usage fees retain their generation order.
        def ordered_fees
          @ordered_fees ||= fees.sort_by.with_index do |fee, index|
            [fee.created_at || Time.at(0).utc, fee.id.to_s, index]
          end
        end
      end
    end
  end
end
