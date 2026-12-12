# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Webhooks
      class SetupIntentSucceededService < BaseService
        Result = BaseResult[:whop_customer, :payment_method]

        def initialize(payment_provider:, event:)
          @payment_provider = payment_provider
          @event = event

          super
        end

        def call
          return result unless data["status"] == "succeeded"
          return result if data["member_id"].blank? || data["payment_method_id"].blank?
          return result unless metadata["lago_organization_id"] == payment_provider.organization_id
          return result unless whop_customer
          return result unless data["checkout_configuration_id"].present? &&
            data["checkout_configuration_id"] == whop_customer.setup_checkout_configuration_id

          attach_result = PaymentProviderCustomers::WhopService.call!(
            :attach_payment_method,
            whop_customer,
            member_id: data["member_id"],
            payment_method_id: data["payment_method_id"],
            payment_instrument: data["payment_instrument"]
          )

          result.whop_customer = attach_result.whop_customer
          result.payment_method = attach_result.payment_method
          result
        end

        private

        attr_reader :payment_provider, :event

        def data
          event["data"] || {}
        end

        def metadata
          data["metadata"] || {}
        end

        # A setup link finished after the customer left this Whop connection must not give it a default method.
        def whop_customer
          @whop_customer ||= begin
            customer = payment_provider.organization.customers.find_by(id: metadata["lago_customer_id"])
            if customer&.payment_provider == "whop" && customer.payment_provider_code == payment_provider.code
              customer.whop_customer
            end
          end
        end
      end
    end
  end
end
