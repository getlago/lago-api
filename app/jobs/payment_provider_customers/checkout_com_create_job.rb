# frozen_string_literal: true

module PaymentProviderCustomers
  class CheckoutComCreateJob < ApplicationJob
    queue_as :providers

    retry_on ActiveJob::DeserializationError

    def perform(checkout_com_customer)
      PaymentProviderCustomers::CheckoutComService.call!(:create, checkout_com_customer)
    end
  end
end
