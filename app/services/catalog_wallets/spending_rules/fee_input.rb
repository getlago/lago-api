# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    FeeInput = Data.define(:fee, :window_started_at, :ranking_amount) do
      # A periodic fee carries no window, as billing starts none after the contract's end. A fee priced from an event
      # keeps its own start: the event can come after the end, before the contract is terminated.
      def self.from_invoiced_fee(fee)
        window_started_at = Time.zone.parse(fee.properties["from_datetime"].to_s) if fee.pay_in_advance_event_transaction_id

        new(fee:, window_started_at:)
      end

      # StageAmount sets ranking_amount to the fee's amount in its stage before ranking, so callers leave it out.
      def initialize(fee:, window_started_at: nil, ranking_amount: BigDecimal(0))
        super
      end
    end
  end
end
