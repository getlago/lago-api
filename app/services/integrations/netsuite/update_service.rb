# frozen_string_literal: true

module Integrations
  module Netsuite
    class UpdateService < Integrations::UpdateService
      CREDENTIAL_FIELDS = %i[account_id client_id client_secret token_id token_secret].freeze

      def initialize(integration:, params:)
        @integration = integration
        @params = params

        super
      end

      def call
        return result.not_found_failure!(resource: "integration") unless integration.is_a?(::Integrations::NetsuiteIntegration)

        unless integration.organization.netsuite_enabled?
          return result.forbidden_failure!(code: "premium_integration_missing")
        end

        old_script_url = integration.script_endpoint_url
        changed_credentials = assign_credentials

        missing_field = missing_credential_field(changed_credentials)
        return result.single_validation_failure!(field: missing_field, error_code: "value_is_mandatory") if missing_field

        integration.name = params[:name] if params.key?(:name)
        integration.code = params[:code] if params.key?(:code)
        integration.script_endpoint_url = params[:script_endpoint_url] if params.key?(:script_endpoint_url)
        integration.sync_credit_notes = params[:sync_credit_notes] if params.key?(:sync_credit_notes)
        integration.sync_invoices = params[:sync_invoices] if params.key?(:sync_invoices)
        integration.sync_payments = params[:sync_payments] if params.key?(:sync_payments)

        return result.record_validation_failure!(record: integration) unless integration.valid?

        # Nango holds the credentials the provider calls use, so it is updated first and Lago saves only on success.
        if changed_credentials.any?
          nango_result = Integrations::Aggregator::UpdateConnectionCredentialsService.call(
            integration:,
            credentials: nango_credentials(changed_credentials)
          )
          return result.fail_with_error!(nango_result.error) unless nango_result.success?
        end

        integration.save!

        if integration.script_endpoint_url != old_script_url
          Integrations::Aggregator::SendRestletEndpointJob.perform_later(integration:)
          Integrations::Aggregator::PerformSyncJob.set(wait: 2.seconds).perform_later(integration:, sync_items: false)
        end

        result.integration = integration
        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      end

      private

      attr_reader :integration, :params

      # Assigns the sent credentials, skipping masked ones, and returns those whose value, read back after
      # the account id setter normalizes it, differs from the stored one. lago-front resends the stored ids
      # and the masked secrets on every edit, which must not count as a change.
      def assign_credentials
        stored = CREDENTIAL_FIELDS.index_with { integration.public_send(it) }

        CREDENTIAL_FIELDS.each do |field|
          next unless params.key?(field)
          next if Types::ObfuscatedStringType.obfuscated?(params[field])

          integration.public_send(:"#{field}=", params[field])
        end

        CREDENTIAL_FIELDS.select { integration.public_send(it).presence != stored[it].presence }
      end

      # NetSuite issues the token and the client (consumer) credentials as id/secret pairs, so a new id needs a
      # new secret. Nango also needs the full TBA set when one credential changes: a new token secret without
      # any token id fails on the missing token id.
      def missing_credential_field(changed_credentials)
        return if changed_credentials.none?

        blank_field = CREDENTIAL_FIELDS.find { integration.public_send(it).blank? }

        if blank_field
          blank_field
        elsif changed_credentials.include?(:token_id) && !new_secret_sent?(:token_secret)
          :token_secret
        elsif changed_credentials.include?(:client_id) && !new_secret_sent?(:client_secret)
          :client_secret
        end
      end

      # Nango requires the account id on every TBA update. A changed one is sent as typed; an unchanged one is
      # Lago's lowercased copy, which Nango uppercases into the realm (1234567_sb1 signs as 1234567_SB1).
      def nango_credentials(changed_credentials)
        credentials = (CREDENTIAL_FIELDS - [:account_id]).index_with { integration.public_send(it) }
        credentials[:account_id] = changed_credentials.include?(:account_id) ? params[:account_id].to_s.strip : integration.account_id
        credentials
      end

      def new_secret_sent?(field)
        params[field].present? && !Types::ObfuscatedStringType.obfuscated?(params[field])
      end
    end
  end
end
