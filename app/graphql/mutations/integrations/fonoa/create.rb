# frozen_string_literal: true

module Mutations
  module Integrations
    module Fonoa
      class Create < BaseMutation
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "organization:integrations:create"

        graphql_name "CreateFonoaIntegration"
        description "Create Fonoa integration"

        input_object_class Types::Integrations::Fonoa::CreateInput

        type Types::Integrations::Fonoa

        def resolve(**args)
          result = ::Integrations::Fonoa::CreateService
            .new(context[:current_user])
            .call(**args.merge(organization_id: current_organization.id))

          result.success? ? result.integration : result_error(result)
        rescue ::BaseService::ThrottlingError
          execution_error(error: "Too Many Requests", status: 429, code: "too_many_provider_requests")
        end
      end
    end
  end
end
