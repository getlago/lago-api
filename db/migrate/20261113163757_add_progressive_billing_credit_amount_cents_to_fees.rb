# frozen_string_literal: true

class AddProgressiveBillingCreditAmountCentsToFees < ActiveRecord::Migration[8.1]
  def change
    # Two steps so existing fees read null (credit never recorded) while new fees default to 0.
    add_column :fees, :progressive_billing_credit_amount_cents, :bigint, if_not_exists: true
    change_column_default :fees, :progressive_billing_credit_amount_cents, from: nil, to: 0
  end
end
