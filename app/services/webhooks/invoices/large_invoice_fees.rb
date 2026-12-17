# frozen_string_literal: true

module Webhooks
  module Invoices
    # Some receivers reject the body of invoices with thousands of fees, so every v1 invoice
    # webhook that embeds fees leaves them out above a threshold when the flag is on.
    module LargeInvoiceFees
      LARGE_INVOICE_FEES_THRESHOLD = 1_500

      private

      def without_fees_when_large(includes)
        return includes unless includes.include?(:fees)
        return includes unless object.organization.feature_flag_enabled?(:omit_large_invoice_webhook_fees)

        if object.fees.count < LARGE_INVOICE_FEES_THRESHOLD
          includes
        else
          includes - [:fees]
        end
      end
    end
  end
end
