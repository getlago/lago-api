# frozen_string_literal: true

# On its own: Postgres refuses to use an enum value in the transaction that added it.
class AddDeactivatedToOrganizationActivationStatus < ActiveRecord::Migration[8.1]
  def change
    add_enum_value :organization_activation_status, "deactivated", if_not_exists: true
  end
end
