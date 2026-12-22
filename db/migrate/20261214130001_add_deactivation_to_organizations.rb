# frozen_string_literal: true

class AddDeactivationToOrganizations < ActiveRecord::Migration[8.1]
  def change
    create_enum :organization_deactivation_reason,
      %w[payment_overdue fraud terms_violation compliance customer_request other]

    # Nullable with no default: metadata-only, and existing organizations stay active.
    add_column :organizations, :deactivation_reason, :enum, enum_type: :organization_deactivation_reason,
      if_not_exists: true
    add_column :organizations, :deactivation_note, :text, if_not_exists: true
    add_column :organizations, :deactivated_at, :datetime, if_not_exists: true
    add_column :organizations, :deactivated_by_user_id, :uuid, if_not_exists: true
    # A CS user who leaves keeps no organization from being saved: the audit log keeps their email.
    add_foreign_key :organizations, :users, column: :deactivated_by_user_id, on_delete: :nullify, validate: false,
      if_not_exists: true

    # Any production organization can be deactivated, sales-led included; only a self-serve one waits for a card.
    # Swapped in one transaction, so no write sees the table without the check.
    remove_check_constraint :organizations,
      "activation_status = 'active' OR (self_serve AND environment = 'production')",
      name: "check_organizations_on_activation_status"
    add_check_constraint :organizations,
      "activation_status = 'active' OR " \
      "(environment = 'production' AND (self_serve OR activation_status = 'deactivated'))",
      name: "check_organizations_on_activation_status", validate: false, if_not_exists: true

    # The deactivation fields are set exactly while the organization is deactivated, and `other` carries a note.
    add_check_constraint :organizations,
      "CASE WHEN activation_status = 'deactivated' " \
      "THEN deactivation_reason IS NOT NULL AND deactivated_at IS NOT NULL " \
      "AND (deactivation_reason <> 'other' OR btrim(coalesce(deactivation_note, '')) <> '') " \
      "ELSE deactivation_reason IS NULL AND deactivation_note IS NULL AND deactivated_at IS NULL " \
      "AND deactivated_by_user_id IS NULL END",
      name: "check_organizations_on_deactivation", validate: false, if_not_exists: true
  end
end
