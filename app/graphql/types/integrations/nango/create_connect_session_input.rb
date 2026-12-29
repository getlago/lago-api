# frozen_string_literal: true

module Types
  module Integrations
    module Nango
      class CreateConnectSessionInput < Types::BaseInputObject
        graphql_name "CreateNangoConnectSessionInput"

        argument :integration_type, Types::Integrations::IntegrationTypeEnum, required: true
        argument :sandbox, Boolean, required: false
      end
    end
  end
end
