# frozen_string_literal: true

module BillingOperations
  class ProcessService < BaseProcessService
    private

    def action_types
      BillingOperation::PERIODIC_ACTIONS.keys
    end
  end
end
