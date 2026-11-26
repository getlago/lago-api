# frozen_string_literal: true

module BillingObjectConnections
  class BuildForResourceService < BaseService
    Result = BaseResult[:billing_object_connections]

    def initialize(resource:, params:)
      @resource = resource
      @params = params
      super
    end

    def call
      return result unless params.key?(:connections)
      return result if connections.blank?

      connections.each do |category, choice|
        next if choice.blank?

        apply_choice(category.to_s, choice)
      end

      result.billing_object_connections = resource.billing_object_connections
      result
    end

    private

    attr_reader :resource, :params

    # See ValidateService: GraphQL supplies an InputObject, REST a plain Hash.
    def connections
      raw = params[:connections]
      return raw if raw.is_a?(Hash)

      raw.respond_to?(:to_hash) ? raw.to_hash : raw
    end

    def customer
      resource.customer
    end

    def apply_choice(category, choice)
      behavior = choice[:behavior].to_s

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
    end

    def resolved_connections
      @resolved_connections ||= ResolveConnectionsService.call(params:, customer:).connections
    end

    def build_override(category, behavior:, connection:)
      connection_attributes = if payment?(category)
        {payment_provider_customer: connection}
      else
        {integration_customer: connection}
      end

      resource.billing_object_connections.new(
        organization_id: resource.organization_id,
        category:,
        behavior:,
        **connection_attributes
      )
    end

    def payment?(category)
      category == BillingObjectConnection::CATEGORIES[:payment]
    end
  end
end
