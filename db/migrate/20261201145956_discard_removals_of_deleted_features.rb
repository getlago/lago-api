# frozen_string_literal: true

class DiscardRemovalsOfDeletedFeatures < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # Deleting a feature or a privilege used to discard only its contract-owned removals,
    # leaving the subscription-owned ones live on a deleted target.
    now = connection.quote(Time.current)

    # Data-only update of the live removals, with no schema change.
    safety_assured do
      execute <<~SQL
        UPDATE entitlement_subscription_feature_removals r
        SET deleted_at = #{now}, updated_at = #{now}
        WHERE r.deleted_at IS NULL
          AND (
            EXISTS (
              SELECT 1 FROM entitlement_features f
              WHERE f.id = r.entitlement_feature_id AND f.deleted_at IS NOT NULL
            )
            OR EXISTS (
              SELECT 1 FROM entitlement_privileges p
              WHERE p.id = r.entitlement_privilege_id AND p.deleted_at IS NOT NULL
            )
          )
      SQL
    end
  end

  def down
    # irreversible
  end
end
