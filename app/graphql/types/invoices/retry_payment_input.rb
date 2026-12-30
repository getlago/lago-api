# frozen_string_literal: true

module Types
  module Invoices
    class RetryPaymentInput < BaseInputObject
      graphql_name "RetryPaymentInput"

      description "Retry payment input arguments"

      argument :connection_code, String, required: false
      argument :id, ID, required: true
      argument :payment_method, Types::PaymentMethods::ReferenceInput, required: false
    end
  end
end
