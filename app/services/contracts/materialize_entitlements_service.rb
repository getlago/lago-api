# frozen_string_literal: true

module Contracts
  # Replaces the entitlements of a contract with copies of its plan's, or with none when it has no plan or
  # follows it, as it then reads them through the plan. With keep_current, the contract keeps its own
  # entitlements and values, and takes neither the plan's ones it overrides nor those it removed: it grants
  # what it did as an override of the plan. As for the rate cards and wallets, the copies send no event of
  # their own. The caller holds the plan FOR SHARE when it is copied, so that no entitlement write on the
  # plan lands in the middle of the copy.
  class MaterializeEntitlementsService < BaseService
    Result = BaseResult

    def initialize(contract:, keep_current: false)
      @contract = contract
      @keep_current = keep_current
      super
    end

    def call
      ActiveRecord::Base.transaction do
        feature_ids = lock_features
        discard_entitlements unless keep_current
        entitlements = plan_entitlements.where(entitlement_feature_id: feature_ids - removed_ids(:entitlement_feature_id))
          .preload(values: :privilege).to_a
        discard_hidden_values(entitlements) if keep_current
        copy(entitlements) if entitlements.any?
        discard_removals
      end

      result
    end

    private

    attr_reader :contract, :keep_current

    delegate :organization, to: :contract

    def plan_entitlements
      catalog_plan_id = contract.catalog_plan_id unless contract.sync_from_plan?
      Entitlement::Entitlement.where(organization:, catalog_plan_id:).where.not(catalog_plan_id: nil)
    end

    # A delete of a feature or privilege holds the feature FOR UPDATE, then discards its entitlements: this
    # waits for it before touching any of them, or the two would deadlock, then reads what it left.
    # In the order of OwnerLockConcern: the plan, then its features by id.
    def lock_features
      entitlements = plan_entitlements.or(contract.entitlements)
      removals = contract.entitlement_removals
      removed_privileges = Entitlement::Privilege.where(id: removals.select(:entitlement_privilege_id))
      features = organization.features
      features.where(id: entitlements.select(:entitlement_feature_id))
        .or(features.where(id: removals.select(:entitlement_feature_id)))
        .or(features.where(id: removed_privileges.select(:entitlement_feature_id)))
        .order(:id).lock("FOR SHARE").pluck(:id)
    end

    # update_all skips callbacks, so it sets updated_at itself.
    def discard_entitlements
      deleted_at = Time.current
      Entitlement::EntitlementValue.where(entitlement: contract.entitlements)
        .update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
      contract.entitlements.update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
    end

    # The features or privileges of the plan that the contract removed, which its copies leave out.
    def removed_ids(column)
      keep_current ? contract.entitlement_removals.where.not(column => nil).pluck(column) : []
    end

    # The removal of a privilege that the plan sets hides the contract's own value too: without the removal,
    # that value would be granted.
    def discard_hidden_values(entitlements)
      privilege_ids = entitlements.flat_map(&:values).map(&:entitlement_privilege_id) & removed_ids(:entitlement_privilege_id)
      deleted_at = Time.current
      Entitlement::EntitlementValue.where(entitlement: contract.entitlements, entitlement_privilege_id: privilege_ids)
        .update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
    end

    # A removal hides what the plan grants. The contract has nothing left to hide, and it must not hide
    # anything again once the contract follows its plan again.
    def discard_removals
      deleted_at = Time.current
      contract.entitlement_removals.update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
    end

    # The contract's own entitlements are only left with keep_current.
    def copy(entitlements)
      ids_by_feature_id = contract.entitlements.pluck(:entitlement_feature_id, :id).to_h
      skipped_privilege_ids = removed_ids(:entitlement_privilege_id) +
        Entitlement::EntitlementValue.where(entitlement: contract.entitlements).pluck(:entitlement_privilege_id)

      rows = entitlements.reject { ids_by_feature_id.key?(it.entitlement_feature_id) }.map do |entitlement|
        {organization_id: organization.id, contract_id: contract.id, entitlement_feature_id: entitlement.entitlement_feature_id}
      end
      if rows.any?
        inserted = Entitlement::Entitlement.insert_all!(rows, returning: %i[entitlement_feature_id id]) # rubocop:disable Rails/SkipsModelValidations
        ids_by_feature_id.merge!(inserted.rows.to_h)
      end

      values = entitlements.flat_map do |entitlement|
        entitlement.ordered_kept_values.reject { skipped_privilege_ids.include?(it.entitlement_privilege_id) }.map do |value|
          {
            organization_id: organization.id,
            entitlement_entitlement_id: ids_by_feature_id.fetch(entitlement.entitlement_feature_id),
            entitlement_privilege_id: value.entitlement_privilege_id,
            value: value.value
          }
        end
      end
      Entitlement::EntitlementValue.insert_all!(values) if values.any? # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
