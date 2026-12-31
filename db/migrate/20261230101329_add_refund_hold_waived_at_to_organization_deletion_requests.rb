# frozen_string_literal: true

class AddRefundHoldWaivedAtToOrganizationDeletionRequests < ActiveRecord::Migration[8.1]
  def change
    # When CS Admin chose to purge without waiting for a refund that could not be sent.
    add_column :organization_deletion_requests, :refund_hold_waived_at, :datetime, if_not_exists: true
  end
end
