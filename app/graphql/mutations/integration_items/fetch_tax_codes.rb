# frozen_string_literal: true

module Mutations
  module IntegrationItems
    class FetchTaxCodes < BaseMutation
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "organization:integrations:update"

      graphql_name "FetchIntegrationTaxCodes"
      description "Fetch integration tax codes"

      argument :integration_id, ID, required: true

      type Types::IntegrationItems::Object.collection_type, null: false

      def resolve(**args)
        integration = current_organization.integrations.find_by(id: args[:integration_id])
        return not_found_error(resource: "integration") unless integration.is_a?(::Integrations::QuickbooksIntegration)

        result = ::Integrations::Aggregator::TaxCodesService.call(integration:)

        result.success? ? result.tax_codes : result_error(result)
      rescue ::BaseService::NextWindowThrottlingError, ::BaseService::ThrottlingError
        execution_error(error: "Too Many Requests", status: 429, code: "too_many_provider_requests")
      end
    end
  end
end
