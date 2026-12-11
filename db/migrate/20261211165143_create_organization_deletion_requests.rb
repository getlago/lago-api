# frozen_string_literal: true

class CreateOrganizationDeletionRequests < ActiveRecord::Migration[8.1]
  def change
    create_enum :organization_deletion_request_status, %w[pending purging purged failed]

    create_table :organization_deletion_requests, id: :uuid do |t|
      # No foreign key on purpose: the request is the record of the deletion, so it outlives the organization row.
      t.uuid :organization_id, null: false, index: {unique: true}
      t.enum :status, enum_type: :organization_deletion_request_status, null: false, default: "pending"
      t.datetime :purge_at, null: false
      t.references :requested_by_user, type: :uuid, foreign_key: {to_table: :users}, index: true
      t.text :reason, null: false
      t.datetime :started_at
      t.datetime :purged_at
      t.datetime :failed_at
      t.integer :attempts, null: false, default: 0
      t.jsonb :last_error
      t.jsonb :deleted_counts, null: false, default: {}
      t.timestamps

      t.index %i[status purge_at]
    end
  end
end
