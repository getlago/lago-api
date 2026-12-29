# frozen_string_literal: true

module Mutations
  module Integrations
    module Nango
      class CreateConnectSession < BaseMutation
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "organization:integrations:create"

        graphql_name "CreateNangoConnectSession"
        description "Creates a Nango connect session bound to the current organization"

        input_object_class Types::Integrations::Nango::CreateConnectSessionInput

        type Types::Integrations::Nango::ConnectSession

        def resolve(integration_type:, sandbox: false)
          result = ::Integrations::Aggregator::CreateConnectSessionService.call(
            organization: current_organization,
            integration_type:,
            sandbox:
          )
          return result_error(result) unless result.success?

          {token: result.token, expires_at: result.expires_at, provider_config_key: result.provider_config_key}
        end
      end
    end
  end
end
