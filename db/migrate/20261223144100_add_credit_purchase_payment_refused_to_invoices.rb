# frozen_string_literal: true

class AddCreditPurchasePaymentRefusedToInvoices < ActiveRecord::Migration[8.1]
  def change
    add_column :invoices, :credit_purchase_payment_refused, :boolean, null: false, default: false, if_not_exists: true
  end
end
