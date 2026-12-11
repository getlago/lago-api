# frozen_string_literal: true

# Deleting a customer checks this foreign key, which the existing `customer_id` indexes cannot serve:
# they only cover kept rows.
class AddPaymentProviderCustomersCustomerIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # A failed concurrent build leaves an invalid index behind, which `if_not_exists`
    # would then keep: drop it so that a retry builds the index again.
    if index_exists?(:payment_provider_customers, nil, name: :index_payment_provider_customers_on_customer_id, valid: false)
      remove_index :payment_provider_customers, name: :index_payment_provider_customers_on_customer_id, algorithm: :concurrently
    end

    add_index :payment_provider_customers, :customer_id, name: :index_payment_provider_customers_on_customer_id, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :payment_provider_customers, name: :index_payment_provider_customers_on_customer_id, algorithm: :concurrently, if_exists: true
  end
end
