# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    FeeInput = Data.define(:fee, :window_started_at, :ranking_amount) do
      # StageAmount sets ranking_amount to the fee's amount in its stage before ranking, so callers leave it out.
      def initialize(fee:, window_started_at: nil, ranking_amount: BigDecimal(0))
        super
      end
    end
  end
end
