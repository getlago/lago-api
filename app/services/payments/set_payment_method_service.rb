# frozen_string_literal: true

module Payments
  class SetPaymentMethodService < BaseService
    Result = BaseResult[:payment]

    def initialize(payment:, provider_payment_method_id:, setup_future_usage: nil)
      @payment = payment
      @provider_payment_method_id = provider_payment_method_id
      @setup_future_usage = setup_future_usage

      super
    end

    def call
      # NOTE: A known method is linked before the provider call, so a provider error
      #       does not leave the payment without it.
      payment_method = find_payment_method
      payment.update!(payment_method:) if payment_method

      # NOTE: The method is linked at this point, so this service also refreshes its details.
      Payments::SetPaymentMethodDataService.call!(payment:, provider_payment_method_id:)

      if payment_method.nil? && reusable? && payment.payment_provider_customer
        payment.update!(payment_method: create_payment_method)
      end

      result.payment = payment
      result
    end

    private

    attr_reader :payment, :provider_payment_method_id, :setup_future_usage

    # NOTE: FindOrCreateFromProviderService matches on the provider customer too, which would
    #       miss methods saved without one, so the lookup here is scoped to the customer only.
    def find_payment_method
      payment.customer.payment_methods
        .where(provider_method_id: provider_payment_method_id)
        .order(:created_at)
        .first
    end

    # NOTE: Only a method set up for off-session use can be charged again, so only those are saved.
    def reusable?
      setup_future_usage.to_s == "off_session"
    end

    def create_payment_method
      method_data = payment.provider_payment_method_data.to_h.stringify_keys

      PaymentMethods::FindOrCreateFromProviderService.call!(
        customer: payment.customer,
        payment_provider_customer: payment.payment_provider_customer,
        provider_method_id: provider_payment_method_id,
        params: {
          provider_payment_methods: [method_data["type"]].compact,
          details: method_data.presence
        },
        # NOTE: A method used to pay one invoice must not replace the default the customer chose.
        set_created_as_default: payment.customer.default_payment_method.nil?
      ).payment_method
    end
  end
end
