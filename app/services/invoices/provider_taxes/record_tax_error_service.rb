# frozen_string_literal: true

module Invoices
  module ProviderTaxes
    class RecordTaxErrorService < BaseService
      Result = BaseResult[:error_detail]

      def initialize(invoice:, code:, message: nil)
        @invoice = invoice
        @code = code
        @message = message

        super
      end

      def call
        invoice.error_details.tax_error.discard_all # rubocop:disable Lago/DiscardAll

        result.error_detail = ErrorDetails::CreateService.call!(
          owner: invoice,
          organization: invoice.organization,
          params: {
            error_code: :tax_error,
            details: {tax_error: code}.tap do |details|
              details[:tax_error_message] = message if message.present?
            end
          }
        ).error_details

        result
      end

      private

      attr_reader :invoice, :code, :message
    end
  end
end
