# frozen_string_literal: true

module BillingObjectConnections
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
      return result if connections.blank? || customer.nil?

      BillingObjectConnection::CATEGORIES.each_value do |category|
        choice = connections[category.to_sym] || {}
        connection = resolve_connection(category, choice)

        if specific?(choice) && connection.nil?
          result.single_validation_failure!(field: :connections, error_code: "connection_not_found")
          result.raise_if_error!
        end

        result.connections[category] = {
          behavior: resolve_behavior(choice),
          code: choice[:code],
          connection:
        }
      end

      result
    rescue BaseService::FailedResult => e
      # raise_if_error! unwinds the transaction on an unresolvable code; the failure is returned
      # rather than propagated so `.call` keeps the BaseService contract.
      e.result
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
      if choice[:code].present?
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
