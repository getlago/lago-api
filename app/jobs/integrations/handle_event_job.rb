# frozen_string_literal: true

module Integrations
  # Runs the handler that an integration registered for an event. The retry rules are the same
  # for every integration.
  class HandleEventJob < ApplicationJob
    queue_as "integrations"

    unique :until_executed, on_conflict: :log

    retry_on Lago::Integrations::Errors::Transient, wait: :polynomially_longer, attempts: 6
    retry_on Lago::Integrations::Errors::NotReady, wait: :polynomially_longer, attempts: 10
    retry_on Lago::Integrations::Errors::Throttled, wait: :polynomially_longer, attempts: 100
    retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25
    # until_executed releases the lock in after_perform, which a discarded run skips.
    discard_on BaseService::NonRetryableFailure do |job, _error|
      job.lock_strategy.unlock(resource: job.lock_key)
    end

    def perform(event, record, integration_customer)
      definition = Lago::Integrations.find_for(integration_customer.integration)
      handler = definition&.subscription(event)&.handler_class
      return unless handler

      handler.call!(record:, link: integration_customer)
    end
  end
end
