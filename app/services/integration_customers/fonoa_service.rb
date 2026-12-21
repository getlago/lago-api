# frozen_string_literal: true

module IntegrationCustomers
  class FonoaService < ::BaseService
    Result = BaseResult[:integration_customer]

    def initialize(integration:, customer:, subsidiary_id:, **params)
      @customer = customer
      @subsidiary_id = subsidiary_id
      @integration = integration
      @params = params&.with_indifferent_access

      super(nil)
    end

    # Fonoa keeps no customer record: each tax calculation sends the customer details, so the link only lives in Lago.
    def create
      new_integration_customer = IntegrationCustomers::BaseCustomer.create!(
        organization_id: integration.organization_id,
        integration:,
        customer:,
        type: "IntegrationCustomers::FonoaCustomer",
        external_customer_id: params[:external_customer_id].presence
      )

      result.integration_customer = new_integration_customer
      result
    end

    private

    attr_reader :integration, :customer, :subsidiary_id, :params
  end
end
