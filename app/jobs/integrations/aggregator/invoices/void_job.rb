# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class VoidJob < ApplicationJob
        include ConcurrencyThrottlable

        queue_as "integrations"

        unique :until_executed, on_conflict: :log

        # NOTE: A void is safe to send again: the action returns an invoice already voided without voiding it twice.
        retry_on LagoHttpClient::HttpError, wait: :polynomially_longer, attempts: 5
        retry_on Net::ReadTimeout, wait: :polynomially_longer, attempts: 6
        retry_on RequestLimitError, wait: :polynomially_longer, attempts: 100
        retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25
        discard_on BaseService::NonRetryableFailure

        def perform(invoice:)
          Integrations::Aggregator::Invoices::VoidService.call!(invoice:)
        end
      end
    end
  end
end
