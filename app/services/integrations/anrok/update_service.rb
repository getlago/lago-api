# frozen_string_literal: true

module Integrations
  module Anrok
    class UpdateService < Integrations::UpdateService
      def initialize(integration:, params:)
        @integration = integration
        @params = params

        super
      end

      def call
        return result.not_found_failure!(resource: "integration") unless integration.is_a?(::Integrations::AnrokIntegration)

        return result.forbidden_failure! unless License.premium?

        integration.name = params[:name] if params.key?(:name)
        integration.code = params[:code] if params.key?(:code)
        api_key_changed = api_key_changed?
        integration.api_key = params[:api_key] if api_key_changed

        return result.record_validation_failure!(record: integration) unless integration.valid?

        # Nango holds the key that provider calls use, so it is updated first and Lago saves only on success.
        if api_key_changed
          nango_result = Integrations::Aggregator::UpdateConnectionCredentialsService.call(
            integration:,
            credentials: {api_key: integration.api_key}
          )
          return result.fail_with_error!(nango_result.error) unless nango_result.success?
        end

        integration.save!

        result.integration = integration
        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      end

      private

      attr_reader :integration, :params

      # NOTE: A form filled with the masked key sends it back unchanged on save.
      def api_key_changed?
        params.key?(:api_key) &&
          !Types::ObfuscatedStringType.obfuscated?(params[:api_key]) &&
          params[:api_key] != integration.api_key
      end
    end
  end
end
