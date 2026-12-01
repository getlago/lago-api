# frozen_string_literal: true

module Webhooks
  module Invoices
    # A catalog invoice keeps the v1 event names but carries the v2 body.
    module ProductCatalogPayload
      include LargeInvoiceFees

      private

      def object_serializer
        if object.product_catalog?
          ::V2::InvoiceSerializer.new(object, root_name: "invoice")
        else
          ::V1::InvoiceSerializer.new(object, root_name: "invoice", includes: without_fees_when_large(v1_includes))
        end
      end
    end
  end
end
