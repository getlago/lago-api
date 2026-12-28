# frozen_string_literal: true

class AddSuccessRedirectUrlToPaymentIntents < ActiveRecord::Migration[8.1]
  def change
    add_column :payment_intents, :success_redirect_url, :string, if_not_exists: true
  end
end
