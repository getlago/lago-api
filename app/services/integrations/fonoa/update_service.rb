# frozen_string_literal: true

module Integrations
  module Fonoa
    class UpdateService < Integrations::UpdateService
      def initialize(integration:, params:)
        @integration = integration
        @params = params

        super
      end

      def call
        return result.not_found_failure!(resource: "integration") unless integration.is_a?(::Integrations::FonoaIntegration)
        return result.forbidden_failure!(code: "premium_integration_missing") unless integration.organization.fonoa_enabled?

        integration.name = params[:name] if params.key?(:name)
        integration.code = params[:code] if params.key?(:code)
        environment_changed = params.key?(:environment) && params[:environment] != integration.environment
        integration.environment = params[:environment] if params.key?(:environment)
        integration.lookup_enabled = params[:lookup_enabled] if params.key?(:lookup_enabled)
        api_key_changed = api_key_changed?
        integration.api_key = params[:api_key] if api_key_changed

        return result.record_validation_failure!(record: integration) unless integration.valid?
        # Checked again under the lock below: this early answer only saves the call to Fonoa.
        return sandbox_failure if production_in_sandbox?

        # A key is valid for one Fonoa environment only, so a new environment checks the stored key again.
        if api_key_changed || environment_changed
          connection = Integrations::Fonoa::ConnectionCheckService.call(integration:)
          return result.fail_with_error!(connection.error) unless connection.success?
        end

        ActiveRecord::Base.transaction do
          # Locked as Organizations::LinkSandboxService locks it, so a link either sees this environment or is seen here.
          Organizations::SandboxLockService.call!(organization: integration.organization, allow_sandbox: true)

          if production_in_sandbox?
            sandbox_failure
          else
            integration.save!
            result.integration = integration
          end
        end

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue ActiveRecord::RecordNotUnique => e
        unique_index_failure!(e, "index_integrations_on_code_and_organization_id" => :code)
      end

      private

      attr_reader :integration, :params

      # NOTE: A form filled with the masked key sends it back unchanged on save.
      def api_key_changed?
        params.key?(:api_key) &&
          !Types::ObfuscatedStringType.obfuscated?(params[:api_key]) &&
          params[:api_key] != integration.api_key
      end

      # A sandbox is never billed, so it only connects the Fonoa test environment.
      def production_in_sandbox?
        integration.organization.sandbox? && integration.environment == "production"
      end

      def sandbox_failure
        result.single_validation_failure!(field: :environment, error_code: CreateService::SANDBOX_REQUIRES_TEST_CREDENTIALS)
      end
    end
  end
end
