# frozen_string_literal: true

module Webhooks
  module Invoices
    class DraftedService < Webhooks::BaseService
      include Webhooks::Invoices::ProductCatalogPayload

      private

      def v1_includes
        without_fees_when_large(%i[customer subscriptions billing_periods fees credits applied_taxes error_details])
      end

      def webhook_type
        "invoice.drafted"
      end

      def object_type
        "invoice"
      end
    end
  end
end
