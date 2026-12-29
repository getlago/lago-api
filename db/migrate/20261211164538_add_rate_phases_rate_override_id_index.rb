# frozen_string_literal: true

# Deleting a rate override checks this foreign key, and the index that leads with `rate_override_id`
# only covers kept rows, which the check cannot use.
# Partial on `rate_override_id IS NOT NULL`, which the check's `rate_override_id = $1` implies.
class AddRatePhasesRateOverrideIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:rate_phases, nil, name: :index_rate_phases_on_rate_override_id_all, valid: false)
      remove_index :rate_phases, name: :index_rate_phases_on_rate_override_id_all, algorithm: :concurrently
    end

    add_index :rate_phases,
      :rate_override_id,
      name: :index_rate_phases_on_rate_override_id_all,
      where: "rate_override_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :rate_phases, name: :index_rate_phases_on_rate_override_id_all, algorithm: :concurrently, if_exists: true
  end
end
