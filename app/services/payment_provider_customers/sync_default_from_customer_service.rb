# frozen_string_literal: true

module PaymentProviderCustomers
  # With multi_connection, the legacy payment_provider and payment_provider_code of a customer name its
  # default payment connection, so a client that only sends them still chooses how the customer pays.
  class SyncDefaultFromCustomerService < BaseService
    Result = BaseResult[:payment_provider_customer]

    def initialize(customer:)
      @customer = customer

      super
    end

    def call
      return result unless customer.organization.feature_flag_enabled?(:multi_connection)

      connection = named_connection

      if connection
        SetAsDefaultService.call!(payment_provider_customer: connection)
      else
        # As without multi_connection, a provider without a connection to it leaves nothing to charge through.
        customer.payment_provider_customers.where(is_default: true)
          .update_all(is_default: false, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      end

      result.payment_provider_customer = connection
      result
    end

    private

    attr_reader :customer

    def named_connection
      connection = customer.provider_customer
      return if connection.nil?
      # A connection written before it recorded its provider stands for the customer's provider.
      return connection if connection.payment_provider_id.nil?

      connection if connection.payment_provider_id == named_payment_provider&.id
    end

    def named_payment_provider
      PaymentProviders::FindService.call(
        organization_id: customer.organization_id,
        code: customer.payment_provider_code,
        payment_provider_type: customer.payment_provider
      ).payment_provider
    end
  end
end
