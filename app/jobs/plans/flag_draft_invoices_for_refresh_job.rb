# frozen_string_literal: true

module Plans
  class FlagDraftInvoicesForRefreshJob < ApplicationJob
    queue_as :default

    # :until_executing, not :until_executed: a plan write committed while a run is in progress must
    # enqueue a new run, otherwise a draft flagged and refreshed early in the run would miss that write.
    unique :until_executing, on_conflict: :log

    def perform(plan_id)
      plan = Plan.find_by(id: plan_id)
      return unless plan

      Plans::FlagDraftInvoicesForRefreshService.call!(plan:)
    end
  end
end
