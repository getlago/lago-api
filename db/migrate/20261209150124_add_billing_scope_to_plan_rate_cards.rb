# frozen_string_literal: true

class AddBillingScopeToPlanRateCards < ActiveRecord::Migration[8.1]
  def change
    create_enum :plan_rate_card_billing_scope, %w[cycle segment]

    add_column :plan_rate_cards, :billing_scope, :enum,
      enum_type: :plan_rate_card_billing_scope,
      default: "segment",
      null: false,
      if_not_exists: true

    # Existing cards retain segment billing; only subsequent inserts default to cycle.
    change_column_default :plan_rate_cards, :billing_scope, from: "segment", to: "cycle"
  end
end
