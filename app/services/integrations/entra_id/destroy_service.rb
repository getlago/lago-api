# frozen_string_literal: true

module Integrations
  module EntraId
    class DestroyService < Integrations::DestroyService
      def call
        return result.not_found_failure!(resource: "integration") unless integration

        ActiveRecord::Base.transaction do
          # A sandbox has no SSO integration of its own. The lock reloads the organization, so the check below reads
          # the methods a concurrent change committed.
          organization = ::Organizations::SandboxLockService.call!(organization: integration.organization).organization
          next result.not_allowed_failure!(code: "enabled_authentication_methods_required") unless can_destroy?(organization)

          result = super

          if result.success?
            organization.disable_entra_id_authentication! if organization.entra_id_authentication_enabled?
            # The sandbox drops the login method production no longer serves.
            ::Organizations::SyncSandboxSettingsService.call!(organization:)
          end

          result
        end
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      end

      private

      def can_destroy?(organization)
        (organization.authentication_methods - [Organizations::AuthenticationMethods::ENTRA_ID]).size >= 1
      end
    end
  end
end
