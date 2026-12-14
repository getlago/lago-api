# frozen_string_literal: true

module PaymentProviderCustomers
  # Makes a payment connection created through the customer's billing configuration its default when the
  # customer has none, as CreateConnectionService does for the first connection. Without it, an invoice of a
  # multi_connection organization resolves no payment connection and is not collected.
  class EnsureDefaultService < ::BaseService
    Result = BaseResult[:payment_provider_customer]

    def initialize(payment_provider_customer:)
      @payment_provider_customer = payment_provider_customer

      super
    end

    def call
      result.payment_provider_customer = payment_provider_customer
      return result unless payment_provider_customer
      return result if payment_provider_customer.customer.payment_provider_customers.exists?(is_default: true)

      payment_provider_customer.update!(is_default: true)

      result
    end

    private

    attr_reader :payment_provider_customer
  end
end
