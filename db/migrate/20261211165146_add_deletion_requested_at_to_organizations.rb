# frozen_string_literal: true

class AddDeletionRequestedAtToOrganizations < ActiveRecord::Migration[8.1]
  def change
    add_column :organizations, :deletion_requested_at, :datetime, if_not_exists: true
  end
end
