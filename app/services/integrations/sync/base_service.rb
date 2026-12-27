# frozen_string_literal: true

module Integrations
  module Sync
    # The shared flow of an outbound sync: skip a record already synced, call the provider, store the
    # external id, report a failure. A handler sets the ACTION and RESOURCE_TYPE constants and defines
    # `payload` and `external_id_from`. It can also define `prepare` and `after_sync`.
    class BaseService < ::BaseService
      Result = BaseResult[:external_id]

      ERROR_WEBHOOKS = {
        accounting: "customer.accounting_provider_error",
        crm: "customer.crm_provider_error"
      }.freeze

      def initialize(record:, link:)
        @record = record
        @link = link

        super
      end

      def call
        result.external_id = existing_resource&.external_id || create_at_provider
        after_sync if result.external_id

        result
      rescue Lago::Integrations::Errors::Refused => e
        deliver_error_webhook(e)
        result.non_retryable_failure!(code: e.code, message: e.message)
      rescue Lago::Integrations::Errors::Transient => e
        deliver_error_webhook(e)
        raise
      rescue Integrations::Aggregator::BasePayload::Failure => e
        raise Lago::Integrations::Errors::NotReady.new(code: e.code), cause: nil
      end

      private

      attr_reader :record, :link

      delegate :integration, :customer, to: :link

      def payload
        raise NotImplementedError
      end

      def external_id_from(_response)
        raise NotImplementedError
      end

      def prepare
      end

      def after_sync
      end

      def definition
        @definition ||= Lago::Integrations.find_for(integration)
      end

      def transport
        @transport ||= Lago::Integrations::Transport::Nango.new(integration:, definition:)
      end

      def existing_resource
        IntegrationResource.find_by(integration:, syncable: record, resource_type: self.class::RESOURCE_TYPE)
      end

      def create_at_provider
        prepare
        external_id = external_id_from(transport.trigger(self.class::ACTION, payload))
        return unless external_id

        IntegrationResource.create!(
          organization_id: integration.organization_id,
          integration:,
          external_id:,
          syncable: record,
          resource_type: self.class::RESOURCE_TYPE
        )

        external_id
      end

      def deliver_error_webhook(error)
        SendWebhookJob.perform_later(
          ERROR_WEBHOOKS.fetch(definition.category),
          customer,
          provider: definition.name,
          provider_code: integration.code,
          provider_error: {message: error.message, error_code: error.code}
        )
      end
    end
  end
end
