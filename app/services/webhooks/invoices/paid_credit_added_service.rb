# frozen_string_literal: true

module Webhooks
  module Invoices
    class PaidCreditAddedService < Webhooks::BaseService
      include Webhooks::Invoices::LargeInvoiceFees

      private

      def object_serializer
        ::V1::InvoiceSerializer.new(
          object,
          root_name: "invoice",
          includes: without_fees_when_large(%i[customer fees applied_taxes applied_invoice_custom_sections])
        )
      end

      def webhook_type
        "invoice.paid_credit_added"
      end

      def object_type
        "invoice"
      end
    end
  end
end
