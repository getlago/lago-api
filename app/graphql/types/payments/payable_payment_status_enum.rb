# frozen_string_literal: true

module Types
  module Payments
    class PayablePaymentStatusEnum < Types::BaseEnum
      graphql_name "PayablePaymentStatusEnum"

      Payment::PAYABLE_PAYMENT_STATUS.each do |type|
        value type
      end
    end
  end
end
