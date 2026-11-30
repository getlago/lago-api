# frozen_string_literal: true

module Webhooks
  module Invoices
    # A catalog invoice keeps the v1 event names but carries the v2 body.
    module ProductCatalogPayload
      LARGE_INVOICE_FEES_THRESHOLD = 1_500

      private

      def object_serializer
        if object.product_catalog?
          ::V2::InvoiceSerializer.new(object, root_name: "invoice")
        else
          ::V1::InvoiceSerializer.new(object, root_name: "invoice", includes: v1_includes)
        end
      end

      # Some receivers reject the body of invoices with thousands of fees.
      def without_fees_when_large(includes)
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
