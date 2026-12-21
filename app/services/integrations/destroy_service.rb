# frozen_string_literal: true

module Integrations
  class DestroyService < BaseService
    Result = BaseResult[:integration]

    def initialize(integration:)
      @integration = integration

      super
    end

    def call
      return result.not_found_failure!(resource: "integration") unless integration

      ActiveRecord::Base.transaction do
        if integration.is_a?(Integrations::AgentStorefrontIntegration)
          # Waits for the enrollments in progress, which lock the storefront for share.
          integration.lock!
          if integration.enrolled_agents?
            result.forbidden_failure!(code: "agent_storefront_has_enrolled_agents").raise_if_error!
          end
        end

        integration.destroy!
      end

      result.integration = integration
      # Sent once committed: Okta and Entra ID destroy inside a transaction that can still roll back.
      after_commit { register_security_log(integration) }
      # Separate hook so a Nango problem can never skip the security log.
      after_commit { delete_nango_connection(integration) }
      result
    rescue BaseService::FailedResult
      result
    end

    private

    attr_reader :integration

    def register_security_log(integration)
      Utils::SecurityLog.produce(
        organization: integration.organization,
        log_type: "integration",
        log_event: "integration.deleted",
        resources: {integration_name: integration.name, integration_type: integration.provider_key}
      )
    end

    def delete_nango_connection(integration)
      return unless Integrations::Aggregator::BaseService::NANGO_INTEGRATION_TYPES.value?(integration.type)

      Integrations::Aggregator::DeleteConnectionService.call(integration:)
    end
  end
end
