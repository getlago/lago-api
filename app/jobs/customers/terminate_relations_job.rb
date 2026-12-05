# frozen_string_literal: true

module Customers
  class TerminateRelationsJob < ApplicationJob
    retry_on BaseLockService::FailedToAcquireLock, wait: :polynomially_longer, attempts: 5

    def perform(customer_id:)
      customer = Customer.with_discarded.find_by(id: customer_id)

      result = Customers::TerminateRelationsService.call(customer:)
      result.raise_if_error!
    end
  end
end
