# frozen_string_literal: true

module Mutations
  module PaymentMethods
    class GenerateCheckoutUrl < BaseMutation
      graphql_name "GenerateCheckoutUrl"

      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "payment_methods:create"

      description "Generates checkout url for payment method"

      argument :customer_id, ID, required: true
      argument :payment_provider_customer_id, ID, required: false,
        description: "Payment connection to set the payment method up with."

      field :checkout_url, String, null: false

      def resolve(**args)
        customer = current_organization.customers.find_by(id: args[:customer_id])

        if customer && current_organization.feature_flag_enabled?(:multi_connection) && args[:payment_provider_customer_id].present?
          payment_provider_customer = customer.payment_provider_customers.find_by(id: args[:payment_provider_customer_id])
          return not_found_error(resource: "payment_provider_customer") unless payment_provider_customer
        end

        result = ::Customers::GenerateCheckoutUrlService.call(customer:, payment_provider_customer:)

        result.success? ? result : result_error(result)
      end
    end
  end
end
