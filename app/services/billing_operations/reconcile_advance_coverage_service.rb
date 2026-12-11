# frozen_string_literal: true

module BillingOperations
  class ReconcileAdvanceCoverageService < BaseProcessService
    private

    def action_types
      ["reconcile_advance_coverage"]
    end
  end
end
