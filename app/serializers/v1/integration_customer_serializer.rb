# frozen_string_literal: true

module V1
  class IntegrationCustomerSerializer < ModelSerializer
    def serialize
      base_response = {
        lago_id: model.id,
        external_customer_id: model.external_customer_id,
        type:,
        integration_code: model&.integration&.code,
        code: model.code,
        is_default: model.is_default,
        category: model.category
      }

      # The Fonoa tax ID check results are internal and not part of the API.
      base_response.merge!((model&.settings || {}).except("lookup_status", "lookup_validation_id"))
    end

    private

    def type
      case model.type
      when "IntegrationCustomers::NetsuiteCustomer"
        "netsuite"
      when "IntegrationCustomers::AnrokCustomer"
        "anrok"
      when "IntegrationCustomers::AvalaraCustomer"
        "avalara"
      when "IntegrationCustomers::FonoaCustomer"
        "fonoa"
      when "IntegrationCustomers::XeroCustomer"
        "xero"
      when "IntegrationCustomers::QuickbooksCustomer"
        "quickbooks"
      when "IntegrationCustomers::HubspotCustomer"
        "hubspot"
      when "IntegrationCustomers::SalesforceCustomer"
        "salesforce"
      end
    end
  end
end
