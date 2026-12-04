# frozen_string_literal: true

module CreditNotes
  module Refunds
    module MissingRefund
      OWNERSHIP_METADATA_KEYS = %i[lago_credit_note_id lago_refund_reason].freeze

      private

      def handle_missing_refund(organization_id, metadata, resource:)
        # NOTE: Credit note refunds set lago_credit_note_id, and lago_refund_reason is reserved for
        #       refunds made without a credit note. lago_invoice_id alone can be copied from outside Lago.
        return result unless OWNERSHIP_METADATA_KEYS.any? { metadata&.key?(it) }

        # NOTE: Only an invoice of this lago organization makes the refund ours
        if Invoice.find_by(id: metadata[:lago_invoice_id], organization_id:)
          result.not_found_failure!(resource:)
        else
          result
        end
      end
    end
  end
end
