# frozen_string_literal: true

module BillingObjectConnections
  # Resolves params[:connections] into a connection snapshot in the form of a hash { category => connection }.
  # For each connection category, the hash contains either:
  #   * the connection resolved from the provided code,
  #   * the customer's default connection when no code is given and the behavior is not skip.
  # A category is left out when its behavior is skip or the customer has no default connection for it.
  # Fails with the error of ResolveConnectionsService, such as connection_not_found for an unknown code.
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
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :customer, :params

    def resolved_connections
      @resolved_connections ||= ResolveConnectionsService.call(params:, customer:, cache: true).connections
    end

    def resolve_snapshot
      BillingObjectConnection::CATEGORIES.values.each_with_object({}) do |category, snapshot|
        choice = resolved_connections[category]
        connection = resolve_choice(category, choice)

        snapshot[category] = connection if connection
      end
    end

    def resolve_choice(category, choice)
      return customer.default_connection(category) if choice.nil?

      case choice[:behavior].to_s
      when BillingObjectConnection::BEHAVIORS[:specific]
        choice[:connection]
      when BillingObjectConnection::BEHAVIORS[:skip]
        nil
      else
        customer.default_connection(category)
      end
    end
  end
end
