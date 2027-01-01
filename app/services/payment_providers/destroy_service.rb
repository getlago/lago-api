# frozen_string_literal: true

module PaymentProviders
  class DestroyService < BaseService
    Result = BaseResult[:payment_provider]

    # `force` deletes a connection that an agent storefront uses, for a connection that must not stay connected.
    def initialize(payment_provider, force: false)
      @payment_provider = payment_provider
      @force = force

      super(payment_provider)
    end

    def call
      return result.not_found_failure!(resource: "payment_provider") unless payment_provider
      return result.forbidden_failure!(code: "payment_provider_used_by_agent_storefront") if !force && used_by_agent_storefront?

      customer_ids = payment_provider.customer_ids

      ActiveRecord::Base.transaction do
        now = Time.current
        payment_provider.payment_provider_customers.update_all(updated_at: now, deleted_at: now) # rubocop:disable Rails/SkipsModelValidations
        # Its Stripe product mappings and stored products go with the connection they belong to.
        invoicing_integration&.destroy!
        payment_provider.discard!

        Customer.where(id: customer_ids).update_all(payment_provider: nil, payment_provider_code: nil, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      end

      # TODO: Create job to unregister webhook

      result.payment_provider = payment_provider
      register_security_log
      result
    end

    private

    attr_reader :payment_provider, :force

    def used_by_agent_storefront?
      payment_provider.is_a?(PaymentProviders::StripeProvider) &&
        payment_provider.organization.agent_storefront_integrations.with_payment_provider_code(payment_provider.code).exists?
    end

    def invoicing_integration
      payment_provider.invoicing_integration if payment_provider.is_a?(PaymentProviders::StripeProvider)
    end

    def register_security_log
      Utils::SecurityLog.produce(
        organization: payment_provider.organization,
        log_type: "integration",
        log_event: "integration.deleted",
        resources: {
          integration_name: payment_provider.name,
          integration_type: payment_provider.class.name.demodulize.delete_suffix("Provider").underscore
        }
      )
    end
  end
end
