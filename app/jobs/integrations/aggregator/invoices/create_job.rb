# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class CreateJob < ApplicationJob
        include ConcurrencyThrottlable

        # NOTE: NetSuite and QuickBooks wait longer to avoid racing in-flight Nango calls; others use
        # polynomial backoff. 6 minutes covers Nango's 5-minute upstream action timeout with a safety margin.
        DELAY_BY_PROVIDER_KEY = {
          "netsuite" => 6.minutes,
          "quickbooks" => 6.minutes
        }.freeze

        queue_as "integrations"

        unique :until_executed, on_conflict: :log

        retry_on LagoHttpClient::HttpError, wait: :polynomially_longer, attempts: 3
        retry_on RequestLimitError, wait: :polynomially_longer, attempts: 100
        retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25
        # NOTE: until_executed releases the lock in after_perform, which a discarded run skips. Release it
        # here, so a manual sync after the cause is fixed is not dropped until the lock expires.
        discard_on BaseService::NonRetryableFailure do |job, _error|
          job.lock_strategy.unlock(resource: job.lock_key)
        end
        # NOTE: A QuickBooks invoice waits for the credit memos of the credit notes it uses, synced by their own job.
        # Once the retries run out, the error webhook is sent and the lock released, as for a discarded run.
        retry_on Integrations::Aggregator::BasePayload::Failure, wait: :polynomially_longer, attempts: 10 do |job, _error|
          Integrations::Aggregator::Invoices::CreateService.new(invoice: job.arguments.first[:invoice])
            .deliver_credit_note_missing_webhook
          job.lock_strategy.unlock(resource: job.lock_key)
        end

        # NOTE: `executions_for` and `determine_delay` are ActiveJob internals used by `retry_on`,
        # not part of its public API. We reuse them so the per-exception execution counter and jitter
        # behave identically to a normal `retry_on`. Revisit this block on Rails upgrades.
        rescue_from(Net::ReadTimeout) do |error|
          attempts = 6
          executions_count = executions_for([Net::ReadTimeout])

          if executions_count >= attempts
            instrument :retry_stopped, error:
            raise
          end

          wait_strategy = DELAY_BY_PROVIDER_KEY.fetch(integration_provider_key, :polynomially_longer)

          retry_job(
            wait: determine_delay(seconds_or_duration_or_algorithm: wait_strategy, executions: executions_count),
            error: error
          )
        end

        def perform(invoice:, find_first: false)
          return if invoice.product_catalog?

          # Note: Look upstream before posting in two cases:
          # - "find_first: true": caller (typically the manual SyncInvoice mutation) suspects
          #   the invoice is not in sync because a prior POST may have landed on NetSuite without
          #   us recording the IntegrationResource. Always reconcile before retrying.
          # - "executions > 1": any retry — a previous attempt may have contacted NetSuite
          #   and the safest assumption is that the record might already exist there.
          #   Skips a duplicate POST that would either fail NetSuite's tranid uniqueness
          #   or duplicate the invoice on Netsuite
          #   A next-window throttling retry never reached the provider, so it is not counted.
          if find_first || provider_attempts > 1
            reconcile_result = Integrations::Aggregator::Invoices::ReconcileService.call!(invoice:)
            return if reconcile_result.external_id.present?
          end

          Integrations::Aggregator::Invoices::CreateService.call!(invoice:)
        end

        private

        def provider_attempts
          executions - exception_executions.fetch("[BaseService::NextWindowThrottlingError]", 0)
        end

        def integration_provider_key
          invoice = arguments.first[:invoice]
          invoice&.customer&.integration_customers&.accounting_kind&.first&.integration&.provider_key
        end
      end
    end
  end
end
