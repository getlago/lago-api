# frozen_string_literal: true

module Entitlement
  module Concerns
    # The plan_entitlement.updated activity log and webhook of the services that write catalog plan entitlement values,
    # so that every write sends the same render. Only sent with the entitlement_events feature flag.
    module PlanEntitlementEventsConcern
      extend ActiveSupport::Concern

      private

      def catalog_plan_entitlement_events?(organization)
        organization.feature_flag_enabled?(:entitlement_events)
      end

      def render_plan_entitlement_values(entitlement)
        ::V2::PlanEntitlementSerializer.new(entitlement).serialize[:values]
      end

      # The kept entitlement with what its serializers read, loaded again on each call.
      def reload_plan_entitlement(id)
        Entitlement.includes(:catalog_plan, :feature, values: :privilege).find_by(id:)
      end

      # The log gets its render from here, where the values are preloaded, so that it does not serialize the
      # entitlement on its own after the commit.
      def send_plan_entitlement_updated_events(entitlement, values_before)
        if Utils::ActivityLog.available?
          render = ::V2::PlanEntitlementSerializer.new(entitlement).serialize
          Utils::ActivityLog.produce_after_commit(
            entitlement, "plan_entitlement.updated",
            changes: {"values" => [values_before, render[:values]]},
            activity_object: render
          )
        end
        SendWebhookJob.perform_after_commit("plan_entitlement.updated", entitlement)
      end
    end
  end
end
