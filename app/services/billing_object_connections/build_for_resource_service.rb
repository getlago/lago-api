# frozen_string_literal: true

module BillingObjectConnections
  # Builds billing_object_connections for an unsaved resource based on params[:connections]
  class BuildForResourceService < BaseService
    Result = BaseResult[:billing_object_connections]

    def initialize(resource:, params:)
      @resource = resource
      @params = params
      super
    end

    def call
      raise ArgumentError, "resource must be unsaved" if resource.persisted?
      return result unless params.key?(:connections)
      return result if resolved_connections.blank?

      resolved_connections.each do |category, choice|
        next if choice.blank?

        apply_choice(category.to_s, choice)
      end

      result.billing_object_connections = resource.billing_object_connections
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :resource, :params

    def customer
      resource.customer
    end

    def resolved_connections
      @resolved_connections ||= ResolveConnectionsService.call(params:, customer:).connections
    end

    def apply_choice(category, choice)
      behavior = choice[:behavior].to_s

      if behavior == BillingObjectConnection::BEHAVIORS[:skip]
        build_override(category, behavior: :skip, connection: nil)
      elsif specific?(behavior)
        build_override(category, behavior: :specific, connection: choice[:connection])
      end
    end

    def specific?(behavior)
      behavior.blank? || behavior == BillingObjectConnection::BEHAVIORS[:specific]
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
