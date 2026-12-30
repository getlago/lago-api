# frozen_string_literal: true

module V1
  class PaymentProviderCustomerSerializer < ModelSerializer
    def serialize
      base_response = {
        lago_id: model.id,
        provider_customer_id: model.provider_customer_id,
        type:,
        payment_provider_code: model.payment_provider.code,
        code: model.code,
        is_default: model.is_default
      }

      base_response.merge!(model.public_settings)
    end

    private

    def type
      case model.type
      when "PaymentProviderCustomers::AdyenCustomer"
        "adyen"
      when "PaymentProviderCustomers::CashfreeCustomer"
        "cashfree"
      when "PaymentProviderCustomers::FlutterwaveCustomer"
        "flutterwave"
      when "PaymentProviderCustomers::GocardlessCustomer"
        "gocardless"
      when "PaymentProviderCustomers::MoneyhashCustomer"
        "moneyhash"
      when "PaymentProviderCustomers::StripeCustomer"
        "stripe"
      when "PaymentProviderCustomers::WhopCustomer"
        "whop"
      end
    end
  end
end
