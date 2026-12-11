# frozen_string_literal: true

class AddAllowedFeeTypesToCoupons < ActiveRecord::Migration[8.1]
  def change
    add_column :coupons, :allowed_fee_types, :string, array: true, null: false, default: [], if_not_exists: true
  end
end
