# frozen_string_literal: true

class AddStartRecordedAtToSubscriptions < ActiveRecord::Migration[8.1]
  def change
    add_column :subscriptions, :start_recorded_at, :datetime, if_not_exists: true
  end
end
