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
      argument :payment_provider_customer_id, ID, required: false

      field :checkout_url, String, null: false

      def resolve(**args)
        customer = current_organization.customers.find_by(id: args[:customer_id])

        if customer && args[:payment_provider_customer_id].present?
          payment_provider_customer = customer.payment_provider_customers.find_by(id: args[:payment_provider_customer_id])
        end

        result = ::Customers::GenerateCheckoutUrlService.call(customer:, payment_provider_customer:)

        result.success? ? result : result_error(result)
      end
    end
  end
end
