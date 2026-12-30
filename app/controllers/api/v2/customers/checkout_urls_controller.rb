# frozen_string_literal: true

module Api
  module V2
    module Customers
      class CheckoutUrlsController < BaseController
        serializable_with ::V2::Customers::CheckoutUrlSerializer, root: :checkout_url

        def create
          if customer.organization.feature_flag_enabled?(:multi_connection) && params[:code].present?
            payment_provider_customer = customer.payment_connection(params[:code])
            return not_found_error(resource: "payment_provider_customer") unless payment_provider_customer
          end

          result = ::Customers::GenerateCheckoutUrlService.call(customer:, payment_provider_customer:)

          if result.success?
            render_checkout_url(
              ::V2::Customers::CheckoutUrlSerializer::CheckoutUrl.new(
                customer:,
                url: result.checkout_url,
                payment_provider: result.payment_provider
              )
            )
          else
            render_error_response(result)
          end
        end

        private

        def resource_name
          "customer"
        end
      end
    end
  end
end
