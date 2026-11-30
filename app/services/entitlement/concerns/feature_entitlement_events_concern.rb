# frozen_string_literal: true

module Entitlement
  module Concerns
    # The plan_entitlement.* and contract_entitlement.* events of a feature or privilege delete, sent to the catalog
    # plans and the contracts it changes. Legacy plans keep their plan.updated. Only sent with the entitlement_events
    # feature flag.
    module FeatureEntitlementEventsConcern
      extend ActiveSupport::Concern

      include ContractEntitlementEventsConcern
      include ContractRemovalsConcern
      include PlanEntitlementEventsConcern

      # What a privilege delete reads before it discards anything: the catalog plan entitlements with a value for the
      # privileges, their values for the activity logs, and the contract renders.
      PrivilegeDeleteEvents = Data.define(:entitlement_ids, :plan_values_before, :contract_renders)

      # What a feature delete reads before it discards anything: the values of every catalog plan entitlement of the
      # feature, keyed by entitlement id, and the contract renders.
      FeatureDeleteEvents = Data.define(:plan_values_before, :contract_renders)

      private

      def feature_entitlement_events?(feature)
        feature.organization.feature_flag_enabled?(:entitlement_events)
      end

      # The default scope of CatalogPlan skips the entitlements of a discarded catalog plan, and the legacy plan rows
      # have no catalog_plan_id.
      def catalog_plan_entitlements_for(feature, privilege_ids: nil)
        organization_id = feature.organization_id
        entitlements = ::Entitlement::Entitlement.where(
          organization_id:,
          entitlement_feature_id: feature.id,
          catalog_plan_id: CatalogPlan.where(organization_id:).select(:id)
        )

        if privilege_ids
          value_entitlement_ids = ::Entitlement::EntitlementValue
            .where(organization_id:, entitlement_privilege_id: privilege_ids)
            .select(:entitlement_entitlement_id)
          entitlements = entitlements.where(id: value_entitlement_ids)
        end

        entitlements.order(:id)
      end

      def feature_contract_removals(feature)
        removals = contract_removals(feature.organization_id)

        removals
          .where(entitlement_feature_id: feature.id)
          .or(removals.where(entitlement_privilege_id: feature.privileges.select(:id)))
      end

      # The contracts with a contract-only grant, a contract value, a feature removal or a privilege removal.
      def contracts_with_own_rows(feature)
        organization_id = feature.organization_id
        entitlement_contract_ids = ::Entitlement::Entitlement
          .where(organization_id:, entitlement_feature_id: feature.id)
          .where.not(contract_id: nil)
          .select(:contract_id)
        contracts = Contract.where(organization_id:)

        contracts.where(id: entitlement_contract_ids)
          .or(contracts.where(id: feature_contract_removals(feature).select(:contract_id)))
          .includes(:organization)
          .order(:id)
      end

      # A contract that removed the feature has no render: the feature did not apply to it, so it gets nothing.
      def contract_renders_before(feature)
        contracts_with_own_rows(feature).filter_map do |contract|
          next unless render_contract_entitlement_events?(contract)

          render = ::Entitlement::SubscriptionEntitlement.for_contract_feature(contract, feature)
          [contract, render_contract_entitlement(render)] if render
        end
      end

      # Called before any value, entitlement or removal of the feature is discarded. Every catalog plan entitlement of
      # the feature is told, with or without values.
      def capture_feature_delete_events(feature)
        return unless feature_entitlement_events?(feature)

        plan_values_before = if render_plan_entitlement_events?(feature.organization)
          catalog_plan_entitlements_for(feature)
            .includes(:catalog_plan, :feature, values: :privilege)
            .to_h { |entitlement| [entitlement.id, ::V2::PlanEntitlementSerializer.new(entitlement).serialize[:values]] }
        else
          {}
        end

        FeatureDeleteEvents.new(plan_values_before:, contract_renders: contract_renders_before(feature))
      end

      # Called in the transaction, after the feature is discarded. The entitlements are read again for the deleted_at
      # written by discard_all!, and rendered with the feature code: Entitlement#feature hides a discarded feature.
      def send_feature_delete_events(feature, captured)
        return if captured.nil?

        entitlements = ::Entitlement::Entitlement.unscoped
          .where(id: captured.plan_values_before.keys)
          .includes(:catalog_plan)
          .order(:id)
        changes = entitlements.map { ["deleted", it, captured.plan_values_before[it.id]] }
        send_plan_entitlement_events(feature.organization, changes, feature_code: feature.code)

        captured.contract_renders.each do |contract, before|
          send_contract_entitlement_events(contract, [[before, nil]])
        end
      end

      # Called before any value or removal is discarded. The services touch the entitlement_ids themselves, flag on or
      # off.
      def capture_privilege_delete_events(feature, privilege_ids)
        return PrivilegeDeleteEvents.new(entitlement_ids: [], plan_values_before: {}, contract_renders: []) if privilege_ids.empty?

        entitlements = catalog_plan_entitlements_for(feature, privilege_ids:)
        plan_values_before = {}
        contract_renders = []

        if feature_entitlement_events?(feature)
          # The webhook carries no values before, only the activity log does.
          if Utils::ActivityLog.available?
            plan_values_before = entitlements.includes(:catalog_plan, :feature, values: :privilege).to_h do |entitlement|
              [entitlement.id, ::V2::PlanEntitlementSerializer.new(entitlement).serialize[:values]]
            end
          end
          contract_renders = contract_renders_before(feature)
        end

        PrivilegeDeleteEvents.new(entitlement_ids: entitlements.ids, plan_values_before:, contract_renders:)
      end

      # Called in the transaction, after the privileges, their values and their removals are discarded.
      def send_privilege_delete_events(feature, captured)
        return unless feature_entitlement_events?(feature)

        send_plan_entitlement_updated_events(feature, captured)
        send_contract_entitlement_updated_events(feature, captured.contract_renders)
      end

      # One event per entitlement, even when several of its privileges are deleted.
      def send_plan_entitlement_updated_events(feature, captured)
        entitlements = ::Entitlement::Entitlement
          .where(id: captured.entitlement_ids)
          .includes(:catalog_plan, :feature, values: :privilege)
          .order(:id)
        changes = entitlements.map { ["updated", it, captured.plan_values_before[it.id]] }
        send_plan_entitlement_events(feature.organization, changes)
      end

      # Every contract with its own rows for the feature is told, even when its render did not change. A privilege
      # delete discards no entitlement row or feature removal, so the feature still applies to the contract.
      def send_contract_entitlement_updated_events(feature, contract_renders)
        contract_renders.each do |contract, before|
          after = ::Entitlement::SubscriptionEntitlement.for_contract_feature(contract, feature)
          send_contract_entitlement_events(contract, [[before, render_contract_entitlement(after)]])
        end
      end
    end
  end
end
