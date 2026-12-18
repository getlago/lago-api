# frozen_string_literal: true

class AddUsageDimensionsChangedAtToSubscriptions < ActiveRecord::Migration[8.1]
  def change
    add_column :subscriptions, :usage_dimensions_changed_at, :datetime, if_not_exists: true
  end
end
