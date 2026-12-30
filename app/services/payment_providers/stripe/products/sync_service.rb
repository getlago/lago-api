# frozen_string_literal: true

module PaymentProviders
  module Stripe
    module Products
      # Replaces the stored products of a Stripe invoicing integration with the active products of its Stripe account.
      class SyncService < BaseService
        include ::Integrations::Aggregator::Concerns::ReplaceItemsConcern

        Result = BaseResult[:items]

        PAGE_SIZE = 100
        MAX_REQUESTS = 25
        # It runs inside a GraphQL request: short timeouts and no retry by the gem.
        # Net::HTTP still repeats a GET once after a read timeout, and the gem has no setting for it:
        # a read that stalls ends after twice the read timeout.
        CLIENT_OPTIONS = {open_timeout: 5, read_timeout: 5, write_timeout: 5, max_network_retries: 0}.freeze
        KEY_REFUSED_ERRORS = [::Stripe::AuthenticationError, ::Stripe::PermissionError].freeze

        def initialize(integration:)
          @integration = integration

          super(integration.stripe_provider)
        end

        def call
          return result.not_found_failure!(resource: "stripe_provider") unless payment_provider

          products = fetch_products
          return result if result.failure?

          result.items = replace_items(item_type: :standard, rows: item_rows(products))
          result
        rescue *KEY_REFUSED_ERRORS => e
          read_failure(e, code: "stripe_key_cannot_read_products", message: "The Stripe key of this connection cannot read products")
        rescue ::Stripe::StripeError => e
          read_failure(e, code: "stripe_unavailable", message: "Stripe did not return the products")
        end

        private

        attr_reader :integration

        # Returns the active products of every page, or fails when they do not fit in MAX_REQUESTS pages.
        def fetch_products
          client = ::Stripe::StripeClient.new(CLIENT_OPTIONS)
          products = []
          starting_after = nil

          MAX_REQUESTS.times do
            params = {active: true, limit: PAGE_SIZE, starting_after:}.compact
            page, = client.request { ::Stripe::Product.list(params, {api_key:}) }
            products.concat(page.data)
            return products unless page.has_more

            starting_after = page.data.last.id
          end

          Rails.logger.warn("Stripe products over the fetch limit #{log_details.merge(fetched: products.size).to_json}")
          result.single_validation_failure!(
            field: :products,
            error_code: "too_many_products",
            meta: {max_items: MAX_REQUESTS * PAGE_SIZE}
          )
        end

        def item_rows(products)
          products.map do |product|
            {
              organization_id:,
              integration_id: integration.id,
              external_id: product.id,
              external_name: product.name,
              external_account_code: product.tax_code,
              item_type: IntegrationItem.item_types[:standard]
            }
          end
        end

        # The log never holds Stripe's message, which can name the key.
        def read_failure(error, code:, message:)
          details = log_details.merge(error: error.class.name, status: error.http_status).compact
          Rails.logger.warn("Stripe products read failed #{details.to_json}")

          result.third_party_failure!(third_party: "Stripe", error_code: code, error_message: message)
        end

        def log_details
          {organization_id:, provider_code: payment_provider.code}
        end
      end
    end
  end
end
