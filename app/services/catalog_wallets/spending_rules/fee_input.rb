# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    FeeInput = Data.define(:fee, :window_started_at, :window_ended_at, :ranking_amount)
  end
end
