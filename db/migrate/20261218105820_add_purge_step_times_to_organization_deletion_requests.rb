# frozen_string_literal: true

class AddPurgeStepTimesToOrganizationDeletionRequests < ActiveRecord::Migration[8.1]
  def change
    # When the purge disconnected what Lago keeps outside its database: a later run does not disconnect again.
    add_column :organization_deletion_requests, :disconnected_at, :datetime, if_not_exists: true
    # When the ClickHouse step started and ended: later runs skip it, and it stops waiting after a limit.
    add_column :organization_deletion_requests, :clickhouse_started_at, :datetime, if_not_exists: true
    add_column :organization_deletion_requests, :clickhouse_purged_at, :datetime, if_not_exists: true
  end
end
