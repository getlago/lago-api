# frozen_string_literal: true

module Mutations
  module Integrations
    module Nango
      class CreateReconnectSession < BaseMutation
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "organization:integrations:update"

        graphql_name "CreateNangoReconnectSession"
        description "Creates a Nango connect session bound to an existing connection of the organization"

        input_object_class Types::Integrations::Nango::CreateReconnectSessionInput

        type Types::Integrations::Nango::ConnectSession

        def resolve(id:)
          integration = current_organization.integrations.find_by(id:)
          result = ::Integrations::Aggregator::CreateReconnectSessionService.call(integration:)
          return result_error(result) unless result.success?

          {token: result.token, expires_at: result.expires_at, provider_config_key: result.provider_config_key}
        end
      end
    end
  end
end
