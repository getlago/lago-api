# frozen_string_literal: true

module Plans
  class FlagDraftInvoicesForRefreshService < BaseService
    Result = BaseResult

    def initialize(plan:)
      @plan = plan
      super
    end

    def call
      return result.not_found_failure!(resource: "plan") unless plan

      matching_subscription_join = ActiveRecord::Base.sanitize_sql_array([
        <<~SQL.squish,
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
        {plan_id: plan.id}
      ])

      # Check subscriptions only for the organization's draft invoices.
      # LIMIT 1 keeps the lateral lookup dependent on each candidate invoice.
      invoice_ids = plan.organization.invoices.draft
        .joins(matching_subscription_join)
        .select(:id)

      Invoice.where(id: invoice_ids) # rubocop:disable Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change
        .update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations

      result
    end

    private

    attr_reader :plan
  end
end
