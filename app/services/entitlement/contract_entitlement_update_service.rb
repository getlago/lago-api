# frozen_string_literal: true

module Entitlement
  # Merges an entitlements map into the overrides of a contract. A value equal to the catalog plan
  # value drops the override, as on v1 subscriptions. With `partial: false` (GraphQL), each feature of the map takes
  # exactly the values sent: a privilege left out no longer applies to the contract. REST keeps merging.
  class ContractEntitlementUpdateService < BaseService
    include ::Entitlement::Concerns::OwnerLockConcern
    include ::Entitlement::Concerns::OverrideOwnerConcern
    include ::Entitlement::Concerns::EntryPathConcern
    include ::Entitlement::Concerns::ContractEntitlementEventsConcern
    include ::Entitlement::Concerns::EntitlementLimitsConcern
    include ::Entitlement::Concerns::FeatureRemovalsConcern

    Result = BaseResult[:entitlements, :failed_field]

    def initialize(contract:, entitlements_params:, partial: true)
      @contract = contract
      @entitlements_params = entitlements_params.to_h.with_indifferent_access
      @partial = partial
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      ActiveRecord::Base.transaction do
        lock_contract!(contract)
        if entitlements_params.present?
          # The limits and the events compare the entitlements before and after the write: a catalog plan write
          # committed between the two reads would count as a change of this call.
          contract.catalog_plan&.lock!("FOR SHARE")
          lock_entry_features!
          entitlements_before = SubscriptionEntitlement.for_contract(contract)
        end
        # NOTE: Without entitlement_events, the write logs and sends nothing.
        events = entitlements_params.present? && render_contract_entitlement_events?(contract)
        update_entitlements
        entitlements_after = SubscriptionEntitlement.for_contract(contract)
        if entitlements_params.present?
          check_entitlement_limits!(contract_counts(entitlements_before), contract_counts(entitlements_after), entitlements_params.keys)
        end
        send_entitlement_events(entitlements_before, entitlements_after) if events
        result.entitlements = entitlements_after
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      # The core service names the failing privilege of an entry on its own result.
      result.failed_field ||= e.result.try(:failed_field)
      result.fail_with_error!(e)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, CONTRACT_UNIQUE_INDEXES)
    end

    private

    attr_reader :contract, :entitlements_params, :partial, :features_by_code
    delegate :organization, to: :contract
    alias_method :partial?, :partial

    # A feature or privilege delete locks the feature FOR UPDATE: a write waits for a delete in progress, and a full
    # input then removes only the privileges left. A code unknown or deleted meanwhile fails on its entry before any
    # write. includes reads the privileges after the lock.
    def lock_entry_features!
      @features_by_code = lock_features!(entitlements_params.keys)
      entitlements_params.each_key do |feature_code|
        not_found_at!(:"entitlements.#{feature_code}", "feature") unless features_by_code.key?(feature_code)
      end
    end

    def update_entitlements
      return if entitlements_params.blank?

      feature_ids = features_by_code.values.map(&:id)

      plan_entitlements_by_feature_id = contract_plan_entitlements(contract)
        .where(entitlement_feature_id: feature_ids)
        .includes(values: :privilege)
        .index_by(&:entitlement_feature_id)

      contract_entitlements_by_feature_id = contract.entitlements
        .where(entitlement_feature_id: feature_ids)
        .includes(values: :privilege)
        .index_by(&:entitlement_feature_id)

      entitlements_params.each do |feature_code, privilege_params|
        path = :"entitlements.#{feature_code}"
        feature = features_by_code[feature_code] || not_found_at!(path, "feature")
        refuse_non_map!(path, privilege_params)

        ContractEntitlementCoreUpdateService.call!(
          contract:,
          feature:,
          privilege_params:,
          plan_entitlement: plan_entitlements_by_feature_id[feature.id],
          sub_entitlement: contract_entitlements_by_feature_id[feature.id],
          path:,
          partial:
        )
      end
    end

    # A feature value is a map, empty for none. Any other value, blank ones included (null, "", false), is refused,
    # as on the catalog plan merge.
    def refuse_non_map!(path, privilege_params)
      return if privilege_params.is_a?(Hash)

      result.single_validation_failure!(field: path, error_code: "value_is_invalid").raise_if_error!
    end

    # One activity log and one webhook per entitlement of the body whose values that apply changed (value, plan value
    # or source). An entitlement left as it was gets none. A feature granted back after its removal is created.
    def send_entitlement_events(entitlements_before, entitlements_after)
      feature_codes = entitlements_params.keys
      before = render_by_code(entitlements_before.select { feature_codes.include?(it.code) })
      after = render_by_code(entitlements_after.select { feature_codes.include?(it.code) })
      changed_codes = (before.keys | after.keys).reject { before[it]&.dig(:values) == after[it]&.dig(:values) }

      # Newest first, in the order of the contract read.
      ordered_codes = after.keys.select { changed_codes.include?(it) } + (changed_codes - after.keys)
      send_contract_entitlement_events(contract, ordered_codes.map { [before[it], after[it]] })
    end

    # The effective entitlements of the contract (catalog plan ones, plus contract rows, minus removals) and the
    # effective values of each, by feature code. An override equal to the plan value is not a row of its own.
    def contract_counts(entitlements)
      {entitlements: entitlements.size, values: entitlements.to_h { [it.code, it.privileges.size] }}
    end

    def render_by_code(contract_entitlements)
      contract_entitlements.to_h { [it.code, render_contract_entitlement(it)] }
    end
  end
end
