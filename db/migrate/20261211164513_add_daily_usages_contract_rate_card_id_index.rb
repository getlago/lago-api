# frozen_string_literal: true

# Deleting a contract rate card checks the two foreign keys of `daily_usages` on `contract_rate_card_id`:
# the `(contract_rate_card_id, usage_date)` index is partial on `contract_id IS NOT NULL` and cannot serve
# the single-column one. Partial on `contract_rate_card_id IS NOT NULL`, as only contract usage sets the
# column, so subscription usage never enters the index; the check's `contract_rate_card_id = $1` implies it.
class AddDailyUsagesContractRateCardIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:daily_usages, nil, name: :index_daily_usages_on_contract_rate_card_id, valid: false)
      remove_index :daily_usages, name: :index_daily_usages_on_contract_rate_card_id, algorithm: :concurrently
    end

    add_index :daily_usages,
      :contract_rate_card_id,
      name: :index_daily_usages_on_contract_rate_card_id,
      where: "contract_rate_card_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :daily_usages, name: :index_daily_usages_on_contract_rate_card_id, algorithm: :concurrently, if_exists: true
  end
end
