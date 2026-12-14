# frozen_string_literal: true

module Types
  module Payments
    class PaymentTypeEnum < Types::BaseEnum
      graphql_name "PaymentTypeEnum"

      Payment::PAYMENT_TYPES.keys.each do |type|
        value type
      end
    end
  end
end
