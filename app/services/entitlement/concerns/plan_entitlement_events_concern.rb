# frozen_string_literal: true

module Entitlement
  module Concerns
    # The plan_entitlement.* activity logs and webhooks of the services that write catalog plan entitlements, so that
    # every write sends the same render. Only sent with the entitlement_events feature flag.
    module PlanEntitlementEventsConcern
      extend ActiveSupport::Concern

      private

      # The events need the plan entitlements rendered before the write, so the render is only built when one of them
      # can be sent.
      def render_plan_entitlement_events?(organization)
        organization.feature_flag_enabled?(:entitlement_events) &&
          (Utils::ActivityLog.available? || send_plan_entitlement_webhooks?(organization))
      end

      # The jobs are enqueued in one bulk push, which skips the endpoint check of SendWebhookJob.perform_later.
      def send_plan_entitlement_webhooks?(organization)
        return @send_plan_entitlement_webhooks if defined?(@send_plan_entitlement_webhooks)

        @send_plan_entitlement_webhooks = organization.webhook_endpoints.exists?
      end

      # One activity log and one webhook per change, in the given order. A change is [action, entitlement,
      # values_before, render]: values_before is nil for a created entitlement, and render is the entitlement as the
      # log shows it, built here when nil and only for the log. A deleted entitlement is sent with the values it had
      # before, which are discarded with it, and with feature_code when its feature is discarded too, as
      # Entitlement#feature hides it.
      def send_plan_entitlement_events(organization, changes, feature_code: nil)
        webhook_jobs = changes.filter_map do |action, entitlement, values_before, render|
          deleted = action == "deleted"

          if Utils::ActivityLog.available?
            render ||= if deleted
              ::V2::PlanEntitlementSerializer.new(entitlement, values: values_before, feature_code:).serialize
            else
              ::V2::PlanEntitlementSerializer.new(entitlement).serialize
            end
            Utils::ActivityLog.produce_after_commit(
              entitlement, "plan_entitlement.#{action}",
              changes: {"values" => [values_before, deleted ? nil : render[:values]]},
              activity_object: render
            )
          end
          next unless send_plan_entitlement_webhooks?(organization)

          webhook_args = ["plan_entitlement.#{action}", entitlement]
          webhook_args << {values: values_before, feature_code:}.compact if deleted
          SendWebhookJob.new(*webhook_args)
        end

        after_commit { ApplicationJob.perform_all_later(webhook_jobs) } if webhook_jobs.any?
      end
    end
  end
end
