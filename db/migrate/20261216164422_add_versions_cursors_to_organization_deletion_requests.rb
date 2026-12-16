# frozen_string_literal: true

class AddVersionsCursorsToOrganizationDeletionRequests < ActiveRecord::Migration[8.0]
  def change
    # Where the purge's sweep of `versions` stopped, per organization: a run picks it up on any container.
    add_column :organization_deletion_requests, :versions_cursors, :jsonb, default: {}, null: false, if_not_exists: true
  end
end
