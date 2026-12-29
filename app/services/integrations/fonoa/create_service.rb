# frozen_string_literal: true

module Integrations
  module Fonoa
    class CreateService < Integrations::CreateService
      include SandboxRule

      TAX_CODES = YAML.safe_load_file(Rails.root.join("config/integrations/fonoa.yml"))
        .fetch("tax_codes")
        .map { |tax_code| tax_code.values_at("code", "label") }
        .freeze

      def call(**args)
        organization = Organization.find_by(id: args[:organization_id])

        return result.forbidden_failure!(code: "premium_integration_missing") unless organization&.fonoa_enabled?

        integration = Integrations::FonoaIntegration.new(
          organization:,
          name: args[:name],
          code: args[:code],
          api_key: args[:api_key],
          environment: args[:environment],
          lookup_enabled: args[:lookup_enabled]
        )
        return result.record_validation_failure!(record: integration) unless integration.valid?
        # Checked again under the lock below: this early answer only saves the call to Fonoa.
        return sandbox_failure if production_in_sandbox?(integration)

        connection = Integrations::Fonoa::ConnectionCheckService.call(integration:)
        return result.fail_with_error!(connection.error) unless connection.success?

        ActiveRecord::Base.transaction do
          if locked_production_in_sandbox?(integration)
            sandbox_failure
          else
            integration.save!
            # Bulk insert: the spec of the tax code file checks every row.
            IntegrationItem.insert_all!(rows(integration)) # rubocop:disable Rails/SkipsModelValidations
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

      # The organization is locked as Organizations::LinkSandboxService locks it, so a link either sees this
      # integration or is seen here.
      def locked_production_in_sandbox?(integration)
        return false unless integration.organization

        Organizations::SandboxLockService.call!(organization: integration.organization, allow_sandbox: true)
        production_in_sandbox?(integration)
      end

      def rows(integration)
        TAX_CODES.map do |code, label|
          {
            organization_id: integration.organization_id,
            integration_id: integration.id,
            item_type: IntegrationItem.item_types[:tax],
            external_id: code,
            external_name: label
          }
        end
      end
    end
  end
end
