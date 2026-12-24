# frozen_string_literal: true

module Integrations
  module Fonoa
    # A sandbox is never billed, so it only connects the Fonoa test environment. Shared by the create and update services.
    module SandboxRule
      SANDBOX_REQUIRES_TEST_CREDENTIALS = "sandbox_requires_test_credentials"

      private

      def production_in_sandbox?(integration)
        integration.organization.sandbox? && integration.environment == "production"
      end

      def sandbox_failure
        result.single_validation_failure!(field: :environment, error_code: SANDBOX_REQUIRES_TEST_CREDENTIALS)
      end
    end
  end
end
