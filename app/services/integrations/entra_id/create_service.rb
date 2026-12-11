# frozen_string_literal: true

module Integrations
  module EntraId
    class CreateService < Integrations::CreateService
      def call(**args) # rubocop:disable Cops/ServiceCallCop
        organization = Organization.find_by(id: args[:organization_id])

        integration = Integrations::EntraIdIntegration.new(
          organization:,
          name: "Entra ID Integration",
          code: "entra_id",
          client_id: args[:client_id],
          client_secret: args[:client_secret],
          domain: args[:domain],
          additional_domains: args[:additional_domains] || [],
          tenant_id: args[:tenant_id],
          host: args[:host]
        )

        ActiveRecord::Base.transaction do
          # A sandbox has no SSO integration of its own: it accepts the sessions of its production's.
          ::Organizations::SandboxLockService.call!(organization:)
          # Read on the row the lock reloaded, so the premium integration cannot be turned off meanwhile.
          next result.forbidden_failure!(code: "premium_integration_missing") unless organization.entra_id_enabled?

          integration.save!
          organization.enable_entra_id_authentication!
          # Production's SSO users keep reaching its sandbox.
          ::Organizations::SyncSandboxSettingsService.call!(organization:,
            enabled_sso_methods: [::Organizations::AuthenticationMethods::ENTRA_ID])
          result.integration = integration
        end

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end
    end
  end
end
