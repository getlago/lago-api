# frozen_string_literal: true

module Entitlement
  module Concerns
    # Reads and writes shared by the services that override plan entitlements, on a subscription or on a contract.
    module OverrideOwnerConcern
      extend ActiveSupport::Concern

      private

      # The plan entitlements a subscription overrides.
      def subscription_plan_entitlements(subscription)
        ::Entitlement::Entitlement.where(plan_id: subscription.plan.parent_id || subscription.plan.id)
      end

      # The catalog plan entitlements a contract overrides. A contract that doesn't follow a catalog plan has none.
      def contract_plan_entitlements(contract)
        if contract.sync_from_plan?
          ::Entitlement::Entitlement.where(catalog_plan_id: contract.catalog_plan_id)
        else
          ::Entitlement::Entitlement.none
        end
      end

      # A contract row without values over a feature that the catalog plan grants changes nothing: it is discarded.
      def discard_empty_contract_entitlement(entitlement)
        entitlement.discard! unless ::Entitlement::EntitlementValue.where(entitlement:).exists?
      end

      # update_all skips the callbacks, so it sets updated_at itself.
      def discarded_columns
        now = Time.current
        {deleted_at: now, updated_at: now}
      end
    end
  end
end
