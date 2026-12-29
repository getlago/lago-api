# frozen_string_literal: true

module Plans
  # Flags the draft invoices of the plan's subscriptions so Clock::RefreshDraftInvoicesJob refreshes them.
  # Runs in Plans::FlagDraftInvoicesForRefreshJob: its cost grows with the number of draft
  # invoices of the organization, so it must not run inside the request transaction.
  class FlagDraftInvoicesForRefreshService < BaseService
    Result = BaseResult

    BATCH_SIZE = 1_000

    # LIMIT 1 keeps the lateral lookup dependent on each candidate invoice. An EXISTS lets the planner
    # pick a hash semi-join that reads every invoice_subscriptions row of the plan's subscriptions.
    MATCHING_SUBSCRIPTION_JOIN_SQL = <<~SQL.squish
      CROSS JOIN LATERAL (
        SELECT 1
        FROM invoice_subscriptions
        INNER JOIN subscriptions
          ON subscriptions.id = invoice_subscriptions.subscription_id
        WHERE invoice_subscriptions.invoice_id = invoices.id
          AND subscriptions.plan_id = :plan_id
        LIMIT 1
      ) matching_subscription
    SQL

    def initialize(plan:)
      @plan = plan
      super
    end

    def call
      return result.not_found_failure!(resource: "plan") unless plan

      # The plan's drafts are read once, without locks, through idx_invoices_organization_id_status.
      # No index returns them in id order, so keyset batching on invoices would scan all the
      # organization's drafts for each batch.
      draft_ids = plan.organization.invoices.draft
        .joins(ActiveRecord::Base.sanitize_sql_array([MATCHING_SUBSCRIPTION_JOIN_SQL, {plan_id: plan.id}]))
        .pluck(:id)

      # One statement per batch, outside any transaction: row locks are held for one batch only.
      # Drafts already flagged are not skipped: a refresh in progress has cleared the flag in its
      # uncommitted transaction, so only an UPDATE that waits on its row lock flags it again.
      draft_ids.each_slice(BATCH_SIZE) do |ids|
        Invoice.draft.where(id: ids) # rubocop:disable Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change
          .update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations
      end

      result
    end

    private

    attr_reader :plan
  end
end
