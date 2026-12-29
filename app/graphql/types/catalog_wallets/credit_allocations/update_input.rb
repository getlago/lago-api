# frozen_string_literal: true

module Types
  module CatalogWallets
    module CreditAllocations
      class UpdateInput < BaseInputObject
        graphql_name "UpdateInput"
        description "Update wallet credit allocation input arguments. The trigger and the product cannot be changed."

        argument :id, ID, required: true

        argument :code, String, required: false
        argument :credit_amount, String, required: false, description: "Credits granted, as a decimal in the wallet currency"
        argument :priority, Integer, required: false

        argument :billing_cycles, Integer, required: false, description: "billing_cycle trigger only. Number of cycles granted, unlimited when null."

        argument :invoice_requires_successful_payment, Boolean, required: false, description: "ongoing_balance trigger only."
        argument :purchase_amount_cents, GraphQL::Types::BigInt, required: false, description: "ongoing_balance trigger only."
        argument :threshold_credits,
          String,
          required: false,
          description: "ongoing_balance trigger only. Balance under which credits are granted, as a decimal in the wallet currency."
      end
    end
  end
end
