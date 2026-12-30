# frozen_string_literal: true

module BillingObjectConnections
  # Copies the connection overrides of a subscription onto the one replacing it on a plan change,
  # so its invoices keep the same connections. Overrides sent with the plan change replace them instead.
  class CarryOverService < BaseService
    Result = BaseResult[:billing_object_connections]

    def initialize(from:, to:, params:)
      @from = from
      @to = to
      @params = params

      super
    end

    def call
      result.billing_object_connections = []
      return result if params.key?(:connections)

      result.billing_object_connections = from.billing_object_connections.map do |override|
        to.billing_object_connections.create!(
          organization_id: override.organization_id,
          category: override.category,
          behavior: override.behavior,
          payment_provider_customer_id: override.payment_provider_customer_id,
          integration_customer_id: override.integration_customer_id
        )
      end

      result
    end

    private

    attr_reader :from, :to, :params
  end
end
