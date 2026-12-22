# frozen_string_literal: true

module Types
  module CatalogWallets
    module CreditAllocations
      class CreateInput < BaseInputObject
        graphql_name "CreateInput"
        description "Create wallet credit allocation input arguments"

        argument :code, String, required: true
        argument :credit_amount, String, required: true, description: "Credits granted, as a decimal in the wallet currency"
        argument :priority, Integer, required: true
        argument :trigger, Types::CatalogWallets::CreditAllocations::TriggerEnum, required: true

        argument :billing_cycles, Integer, required: false, description: "billing_cycle trigger only. Number of cycles granted, unlimited when null."
        argument :product_code, String, required: false, description: "billing_cycle trigger only, required. Product priced on the plan or the contract of the wallet."
        argument :product_filter_code, String, required: false, description: "billing_cycle trigger only. Filter of that product."

        argument :invoice_requires_successful_payment, Boolean, required: false, description: "ongoing_balance trigger only, required."
        argument :purchase_amount_cents, GraphQL::Types::BigInt, required: false, description: "ongoing_balance trigger only, required."
        argument :threshold_credits,
          String,
          required: false,
          description: "ongoing_balance trigger only, required. Balance under which credits are granted, as a decimal in the wallet currency."
      end
    end
  end
end
