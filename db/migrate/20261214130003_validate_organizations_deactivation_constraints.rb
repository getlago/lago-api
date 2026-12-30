# frozen_string_literal: true

class ValidateOrganizationsDeactivationConstraints < ActiveRecord::Migration[8.1]
  def change
    validate_check_constraint :organizations, name: "check_organizations_on_activation_status"
    validate_check_constraint :organizations, name: "check_organizations_on_deactivation"
    validate_foreign_key :organizations, :users, column: :deactivated_by_user_id
  end
end
