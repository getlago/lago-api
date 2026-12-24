# frozen_string_literal: true

module PaymentProviderCustomers
  class SetAsDefaultService < ::BaseService
    Result = BaseResult[:payment_provider_customer]

    def initialize(payment_provider_customer:)
      @payment_provider_customer = payment_provider_customer

      super
    end

    def call
      return result.not_found_failure!(resource: "payment_provider_customer") unless payment_provider_customer

      if payment_provider_customer.is_default?
        result.payment_provider_customer = payment_provider_customer
        return result
      end

      ActiveRecord::Base.transaction do
        payment_provider_customer.customer.payment_provider_customers
          .where.not(id: payment_provider_customer.id)
          .update_all(is_default: false, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
        payment_provider_customer.update!(is_default: true)
        sync_customer_payment_provider
      end

      result.payment_provider_customer = payment_provider_customer

      result
    end

    private

    attr_reader :payment_provider_customer

    # With multi_connection, the legacy fields read by REST clients name the default connection.
    def sync_customer_payment_provider
      customer = payment_provider_customer.customer
      return unless customer.organization.feature_flag_enabled?(:multi_connection)

      payment_provider = payment_provider_customer.payment_provider
      if payment_provider
        customer.update!(payment_provider: payment_provider.payment_type, payment_provider_code: payment_provider.code)
      elsif payment_provider_customer.manual?
        customer.update!(payment_provider: nil, payment_provider_code: nil)
      end
    end
  end
end
