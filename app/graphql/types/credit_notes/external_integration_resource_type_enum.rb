# frozen_string_literal: true

module Types
  module CreditNotes
    class ExternalIntegrationResourceTypeEnum < Types::BaseEnum
      graphql_name "CreditNoteExternalIntegrationResourceTypeEnum"

      value "credit_note"
      value "refund_receipt"
    end
  end
end
