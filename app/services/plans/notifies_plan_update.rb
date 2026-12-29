# frozen_string_literal: true

module Plans
  # Emits plan.updated (webhook, activity log, draft invoices refresh flag) for a charge-level write
  # on a plan without a parent. Child plans emit nothing here: their charges are written through the
  # cascade and override services, which do not notify.
  # The including service provides a private `notify_plan_update` reader, false for internal callers
  # such as Plans::UpdateService, which emits these events itself.
  module NotifiesPlanUpdate
    extend ActiveSupport::Concern

    class_methods do
      # The plan lambda must be nil-safe: ActivityLogMiddleware evaluates the record and the condition
      # before `call`, even when the record could not be found.
      def notifies_plan_update(plan:)
        activity_loggable(
          action: "plan.updated",
          record: plan,
          condition: -> {
            record = instance_exec(&plan)
            notify_plan_update && record.present? && record.parent_id.nil?
          }
        )
      end
    end

    private

    def notify_plan_update!(plan)
      return unless notify_plan_update && plan && plan.parent_id.nil?

      Plans::FlagDraftInvoicesForRefreshJob.perform_after_commit(plan.id)
      SendWebhookJob.perform_after_commit("plan.updated", plan)
    end
  end
end
