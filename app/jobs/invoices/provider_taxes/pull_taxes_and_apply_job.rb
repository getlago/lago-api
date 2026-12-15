# frozen_string_literal: true

module Invoices
  module ProviderTaxes
    class PullTaxesAndApplyJob < ApplicationJob
      queue_as "providers"

      unique :until_executed, on_conflict: :log, lock_ttl: 12.hours

      retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25
      retry_on LagoHttpClient::HttpError, wait: :polynomially_longer, attempts: 6
      retry_on OpenSSL::SSL::SSLError, wait: :polynomially_longer, attempts: 6
      retry_on Net::ReadTimeout, wait: :polynomially_longer, attempts: 6
      retry_on Net::OpenTimeout, wait: :polynomially_longer, attempts: 6
      retry_on Integrations::Fonoa::TransientError, wait: :polynomially_longer, attempts: 6
      retry_on(*Integrations::Aggregator::BaseService.retryable_errors, wait: :polynomially_longer, attempts: 6)
      retry_on BaseLockService::FailedToAcquireLock, ActiveRecord::StaleObjectError, wait: :polynomially_longer, attempts: MAX_LOCK_RETRY_ATTEMPTS
      retry_on Sequenced::SequenceError, wait: :polynomially_longer, attempts: 15, jitter: 0.75

      # A worker shutdown is no failure: Sidekiq requeues the job. The block never raises, as Active Job
      # would then report its error in place of the job's.
      after_discard do |job, error|
        next unless error.is_a?(StandardError)

        Invoices::CloseCreditPurchaseService.call!(
          invoice: job.arguments.first&.dig(:invoice),
          error_code: Invoices::CloseCreditPurchaseService::EXHAUSTED_ERROR_CODE,
          error_message: Invoices::CloseCreditPurchaseService::EXHAUSTED_ERROR_MESSAGE,
          notify_customer: true
        )
      rescue => e
        Sentry.capture_exception(e)
      end

      def perform(invoice:)
        Invoices::ProviderTaxes::PullTaxesAndApplyService.call!(invoice:)
      end
    end
  end
end
