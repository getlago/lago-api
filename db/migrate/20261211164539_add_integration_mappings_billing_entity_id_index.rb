# frozen_string_literal: true

# Deleting a billing entity cascades to its mappings through this foreign key, and `billing_entity_id`
# only comes fourth in an index that leads with `mappable_type`.
# Partial on `billing_entity_id IS NOT NULL`, which the check's `billing_entity_id = $1` implies.
class AddIntegrationMappingsBillingEntityIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:integration_mappings, nil, name: :index_integration_mappings_on_billing_entity_id, valid: false)
      remove_index :integration_mappings, name: :index_integration_mappings_on_billing_entity_id, algorithm: :concurrently
    end

    add_index :integration_mappings,
      :billing_entity_id,
      name: :index_integration_mappings_on_billing_entity_id,
      where: "billing_entity_id IS NOT NULL",
      algorithm: :concurrently,
      if_not_exists: true
  end

  def down
    remove_index :integration_mappings, name: :index_integration_mappings_on_billing_entity_id, algorithm: :concurrently, if_exists: true
  end
end
