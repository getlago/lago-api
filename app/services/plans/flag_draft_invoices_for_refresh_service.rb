# frozen_string_literal: true

module Plans
  # Flags the draft invoices of the plan's subscriptions so Clock::RefreshDraftInvoicesJob refreshes them.
  # Runs in Plans::FlagDraftInvoicesForRefreshJob: its cost grows with the number of draft
  # invoices of the organization, so it must not run inside the request transaction.
  class FlagDraftInvoicesForRefreshService < BaseService
    Result = BaseResult

    BATCH_SIZE = 1_000

    SUBSCRIPTION_ON_PLAN_SQL = <<~SQL.squish
      EXISTS (
        SELECT 1
        FROM invoice_subscriptions
        INNER JOIN subscriptions
          ON subscriptions.id = invoice_subscriptions.subscription_id
        WHERE invoice_subscriptions.invoice_id = invoices.id
          AND subscriptions.plan_id = :plan_id
      )
    SQL

    def initialize(plan:)
      @plan = plan
      super
    end

    def call
      return result.not_found_failure!(resource: "plan") unless plan

      # Candidates are read once through idx_invoices_organization_id_status. No index returns them in
      # id order, so keyset batching on invoices would scan all the organization's drafts for each batch.
      # Drafts already flagged are skipped: the refresh clears the flag before reading the plan.
      draft_ids = plan.organization.invoices.draft.where(ready_to_be_refreshed: false).pluck(:id)

      # One statement per batch, outside any transaction: row locks are held for one batch only.
      # Status and flag are checked again as drafts can be finalized or flagged in between.
      draft_ids.each_slice(BATCH_SIZE) do |ids|
        Invoice.draft # rubocop:disable Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change
          .where(id: ids, ready_to_be_refreshed: false)
          .where(SUBSCRIPTION_ON_PLAN_SQL, plan_id: plan.id)
          .update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations
      end

      result
    end

    private

    attr_reader :plan
  end
end
