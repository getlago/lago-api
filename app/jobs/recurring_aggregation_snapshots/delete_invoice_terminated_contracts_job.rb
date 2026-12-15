# frozen_string_literal: true

module RecurringAggregationSnapshots
  class DeleteInvoiceTerminatedContractsJob < ApplicationJob
    queue_as "low_priority"

    retry_on ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, ActiveRecord::Deadlocked,
      wait: :polynomially_longer, attempts: 10

    def perform(invoice)
      RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService.call!(invoice:)
    end
  end
end
