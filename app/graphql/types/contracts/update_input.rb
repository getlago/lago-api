# frozen_string_literal: true

module Types
  module Contracts
    class UpdateInput < BaseInputObject
      graphql_name "UpdateContractInput"
      description "Update contract input arguments"

      argument :id, ID, required: true

      argument :name, String, required: false
      # Optional: a plan-less contract prices through directly attached cards.
      argument :plan_code, String, required: false
      # Only for a draft or pending contract. True overwrites the contract with its plan's current configuration.
      argument :sync_from_plan, Boolean, required: false
      # Not editable: only the current currency, or the new plan's when the plan changes, is accepted.
      argument :currency, Types::CurrencyEnum, required: false

      argument :billing_anchor_date, GraphQL::Types::ISO8601Date, required: false
      argument :ended_at, GraphQL::Types::ISO8601DateTime, required: false
      argument :started_at, GraphQL::Types::ISO8601DateTime, required: false

      argument :billing_entity_id, ID, required: false
      argument :connections, Types::Connections::Input, required: false
      argument :consolidate_invoice, Boolean, required: false
      argument :invoice_custom_section, Types::InvoiceCustomSections::ReferenceInput, required: false
      argument :payment_method, Types::PaymentMethods::ReferenceInput, required: false
      argument :purchase_order_number, String, required: false
      # The contract's own taxes, before its plan's. Omit or null to keep them, unless plan_code or
      # sync_from_plan replaces them, [] to remove them.
      argument :tax_codes, [String], required: false
    end
  end
end
