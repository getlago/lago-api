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
        result.connections[category] = resolve_connection(category)
      end

      result
    end

    private

    attr_reader :customer, :params, :cache

    # See ValidateService: GraphQL supplies an InputObject, REST a plain Hash.
    def connections
      return @connections if defined?(@connections)

      raw = params[:connections]
      @connections = if raw.is_a?(Hash)
        raw
      else
        raw.respond_to?(:to_hash) ? raw.to_hash : raw
      end
    end

    def resolve_connection(category)
      choice = connections[category.to_sym]

      return if choice.blank?
      return unless specific?(choice)
      return if choice[:code].blank?

      if payment?(category)
        payment_connection(choice[:code])
      else
        integration_connection(category, choice[:code])
      end
    end

    def specific?(choice)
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
