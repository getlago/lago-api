# frozen_string_literal: true

module BillingObjectConnections
  # Resolves params[:connections] into a set of hashes representing billing object connections:
  # * for each connection in params[:connections], it returns a hash in the form
  #   { behavior:, code:, connection: }
  # * connection is looked up on the customer based on the provided behavior and code
  # * with cache set to true, reads the customer's payment and integration customers
  #   associations instead of querying per category (preload them on a collection)
  # * fails with connection_not_found validation error if the code doesn't match any of
  #   the customer's connections within the corresponding category
  # * fails with customer not_found when connections are given for a resource without a customer
  class ResolveConnectionsService < BaseService
    Result = BaseResult[:connections]

    def initialize(customer:, params:, cache: false)
      @customer = customer
      @params = params
      @cache = cache
      super
    end

    def call
      result.connections = {}

      return result unless params.key?(:connections)
      return result if connections.blank?

      if customer.nil?
        result.not_found_failure!(resource: "customer")
        result.raise_if_error!
      end

      connections.each do |category, choice|
        next if choice.blank?

        connection = resolve_connection(category.to_s, choice)

        if specific?(choice) && connection.nil?
          result.single_validation_failure!(field: :connections, error_code: "connection_not_found")
          result.raise_if_error!
        end

        result.connections[category.to_s] = {
          behavior: resolve_behavior(choice),
          code: choice[:code],
          connection:
        }
      end

      result
    end

    private

    attr_reader :customer, :params, :cache

    # See ValidateService: GraphQL supplies an InputObject, REST a plain Hash.
    def connections
      @connections ||= if params[:connections].is_a?(Hash)
        params[:connections]
      elsif params[:connections].respond_to?(:to_hash)
        params[:connections].to_hash
      else
        params[:connections]
      end
    end

    def resolve_behavior(choice)
      if specific?(choice)
        BillingObjectConnection::BEHAVIORS[:specific]
      else
        choice[:behavior] || BillingObjectConnection::INHERIT_BEHAVIOR
      end
    end

    def resolve_connection(category, choice)
      return unless specific?(choice)
      return if choice[:code].blank?

      if payment?(category)
        payment_connection(choice[:code])
      else
        integration_connection(category, choice[:code])
      end
    end

    def specific?(choice)
      return false if choice.blank?

      behavior = choice[:behavior].to_s
      behavior.blank? || behavior == BillingObjectConnection::BEHAVIORS[:specific]
    end

    def payment?(category)
      category == BillingObjectConnection::CATEGORIES[:payment]
    end

    def payment_connection(code)
      if cache
        customer.payment_provider_customers.detect { it.code == code }
      else
        customer.payment_connection(code)
      end
    end

    def integration_connection(category, code)
      if cache
        customer.integration_customers.detect { it.category == category && it.code == code }
      else
        customer.integration_connection(category, code)
      end
    end
  end
end
