# frozen_string_literal: true

module PaymentProviderCustomers
  class WhopCreateJob < ApplicationJob
    queue_as :providers

    retry_on ActiveJob::DeserializationError
    retry_on LagoHttpClient::HttpError, Net::OpenTimeout, Net::ReadTimeout, wait: :polynomially_longer, attempts: 6

    def perform(whop_customer)
      PaymentProviderCustomers::WhopService.call!(:create, whop_customer)
    end
  end
end
