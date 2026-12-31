# frozen_string_literal: true

module CreditNotes
  module Refunds
    module MissingRefund
      OWNERSHIP_METADATA_KEYS = %i[lago_credit_note_id].freeze

      private

      def handle_missing_refund(organization_id, metadata, resource:)
        # NOTE: Refunds that Lago creates for a credit note set lago_credit_note_id.
        #       lago_invoice_id alone can be copied onto a refund made outside Lago.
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
