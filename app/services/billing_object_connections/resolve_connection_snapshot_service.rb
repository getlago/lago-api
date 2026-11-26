# frozen_string_literal: true

module BillingObjectConnections
  class ResolveConnectionSnapshotService < BaseService
    Result = BaseResult[:connection_snapshot]

    def initialize(customer:, params: {})
      @customer = customer
      @params = params

      super
    end

    def call
      result.connection_snapshot = resolve_snapshot
      result
    end

    private

    attr_reader :customer, :params

    def resolve_snapshot
      BillingObjectConnection::CATEGORIES.values.each_with_object({}) do |category, snapshot|
        snapshot[category] = resolved_connections[category] || customer.default_connection(category)
      end
    end

    def connection(category)

      if behavior == BillingObjectConnection::BEHAVIORS[:skip]
        build_override(category, behavior: :skip, connection: nil)
      elsif behavior != BillingObjectConnection::INHERIT_BEHAVIOR
        connection = resolved_connections[category]

        if connection.nil?
          result.single_validation_failure!(field: :connections, error_code: "connection_not_found")
          result.raise_if_error!
        end

        build_override(category, behavior: :specific, connection:)
    end

    def resolved_connections
      @resolved_connections ||= ResolveConnectionsService.call(params:, customer:, cache: true).connections
    end
  end
end
