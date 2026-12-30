# frozen_string_literal: true

module Mutations
  module Integrations
    module Fonoa
      class Update < BaseMutation
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "organization:integrations:update"

        graphql_name "UpdateFonoaIntegration"
        description "Update Fonoa integration"

        input_object_class Types::Integrations::Fonoa::UpdateInput

        type Types::Integrations::Fonoa

        def resolve(**args)
          integration = current_organization.integrations.find_by(id: args[:id])
          result = ::Integrations::Fonoa::UpdateService.call(integration:, params: args)

          result.success? ? result.integration : result_error(result)
        rescue ::BaseService::ThrottlingError
          execution_error(error: "Too Many Requests", status: 429, code: "too_many_provider_requests")
        end
      end
    end
  end
end
