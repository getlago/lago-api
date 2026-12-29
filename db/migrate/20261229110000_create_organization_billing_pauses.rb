# frozen_string_literal: true

class CreateOrganizationBillingPauses < ActiveRecord::Migration[8.1]
  def change
    create_table :organization_billing_pauses, id: :uuid do |t|
      t.references :organization, type: :uuid, null: false, foreign_key: true
      t.datetime :started_at, null: false
      t.datetime :ended_at, null: false
      t.datetime :caught_up_at
      t.timestamps

      # The billing clocks read it on every run.
      t.index :organization_id, where: "caught_up_at IS NULL", name: "index_organization_billing_pauses_catching_up"
      t.check_constraint "ended_at >= started_at", name: "check_organization_billing_pauses_on_dates"
    end
  end
end
