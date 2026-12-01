# frozen_string_literal: true

module Types
  module Invoices
    class CreateInvoiceInput < BaseInputObject
      graphql_name "CreateInvoiceInput"

      description "Create Invoice input arguments"

      argument :billing_entity_id, ID, required: false
      argument :connections, Types::Connections::Input, required: false
      argument :currency, Types::CurrencyEnum, required: false
      argument :customer_id, ID, required: true
      argument :fees, [Types::Invoices::FeeInput], required: true
      argument :invoice_custom_section, Types::InvoiceCustomSections::ReferenceInput, required: false
      argument :payment_method, Types::PaymentMethods::ReferenceInput, required: false
      argument :payment_term, Types::PaymentTerms::Input, required: false
      argument :purchase_order_number, String, required: false
      argument :voided_invoice_id, ID, required: false
    end
  end
end
