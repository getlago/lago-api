# frozen_string_literal: true

module PaymentProviders
  class BaseService < BaseService
    SANDBOX_REQUIRES_TEST_CREDENTIALS = "sandbox_requires_test_credentials"
    UNAVAILABLE_IN_SANDBOX = "payment_provider_unavailable_in_sandbox"

    # Guarantees security logging for payment provider creation and updates.
    # Subclasses are unaware of the logging — the only requirement
    # is that `result.{type}_provider` is set upon the successful `create_or_update`.
    #
    # TODO: Once payment provider services migrate to the standard `call` pattern,
    #       this can be refactored into a `BaseService` around-middleware.
    module SecurityLogging
      def create_or_update(...)
        super.tap { |r| register_security_log(extract_provider(r)) if r.success? }
      end
    end

    # Runs `create_or_update` in a transaction, so the organization row that `live_credentials_in_sandbox?` locks stays
    # locked until the provider is saved.
    module SandboxLocking
      def create_or_update(...)
        ApplicationRecord.transaction { super }
      end
    end

    def self.inherited(subclass)
      super
      subclass.prepend(SandboxLocking)
      # Prepended last, so it logs once the transaction has committed.
      subclass.prepend(SecurityLogging)
    end

    private

    # A sandbox is never billed, so it only connects test-mode credentials, which cannot charge a real card. The
    # organization is locked as Organizations::LinkSandboxService locks it, so a link either sees this provider or is
    # seen here.
    def live_credentials_in_sandbox?(payment_provider)
      Organizations::SandboxLockService.call!(organization: payment_provider.organization, allow_sandbox: true)
      payment_provider.organization.sandbox? && !payment_provider.test_mode_credentials?
    end

    # Test credentials would pass: the user can fix the field.
    def refuse_sandbox_credentials(field:)
      result.single_validation_failure!(field:, error_code: SANDBOX_REQUIRES_TEST_CREDENTIALS)
    end

    # No credentials of this provider can prove test mode here, so nothing the user sends would pass.
    def refuse_unavailable_in_sandbox
      result.forbidden_failure!(code: UNAVAILABLE_IN_SANDBOX)
    end

    def payment_provider_code_changed?(payment_provider, old_code, args)
      payment_provider.persisted? && args.key?(:code) && old_code != args[:code]
    end

    def integration_type
      self.class.name.demodulize.delete_suffix("Service").underscore
    end

    def extract_provider(result)
      result.send("#{integration_type}_provider")
    end

    def register_security_log(provider)
      event = provider.previous_changes.key?("id") ? "created" : "updated"

      resources = {integration_name: provider.name, integration_type:}

      if event == "updated"
        diff = provider.previous_changes.except("updated_at", "secrets")
          .to_h.transform_keys(&:to_sym)
          .transform_values { |v| {deleted: v[0], added: v[1]}.compact }
        resources.merge!(diff)
      end

      Utils::SecurityLog.produce(
        organization: provider.organization,
        log_type: "integration",
        log_event: "integration.#{event}",
        resources:
      )
    end
  end
end
