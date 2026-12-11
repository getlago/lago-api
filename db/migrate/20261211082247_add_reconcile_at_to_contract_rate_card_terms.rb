# frozen_string_literal: true

class AddReconcileAtToContractRateCardTerms < ActiveRecord::Migration[8.1]
  def change
    add_column :contract_rate_cards_terms, :reconcile_at, :datetime, if_not_exists: true
  end
end
