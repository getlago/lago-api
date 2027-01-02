# frozen_string_literal: true

module PaymentProviderCustomers
  class CheckoutComCustomer < BaseCustomer
    # The last payment of the recurring series, sent as previous_payment_id on
    # merchant-initiated payments so Checkout.com can link the series.
    settings_accessors :previous_payment_id

    # A hosted payment creates the Checkout.com customer from the email in the
    # request, so a payment URL does not need a synced provider customer first.
    def require_provider_payment_id?
      false
    end
  end
end
