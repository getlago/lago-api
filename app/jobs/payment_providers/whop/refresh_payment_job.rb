# frozen_string_literal: true

module PaymentProviders
  module Whop
    class RefreshPaymentJob < ApplicationJob
      queue_as "providers"

      unique :until_executed, on_conflict: :log

      retry_on LagoHttpClient::HttpError, Invoices::Payments::ConnectionError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 3

      def perform(payment)
        PaymentProviders::Whop::Payments::RefreshService.call!(payment:)
      end
    end
  end
end
