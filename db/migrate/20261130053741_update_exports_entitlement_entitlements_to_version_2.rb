# frozen_string_literal: true

class UpdateExportsEntitlementEntitlementsToVersion2 < ActiveRecord::Migration[8.1]
  def change
    update_view :exports_entitlement_entitlements, version: 2, revert_to_version: 1
  end
end
