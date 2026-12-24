# frozen_string_literal: true

module Contracts
  # Replaces the entitlements of a contract that doesn't follow its plan with copies of its plan's, or with
  # none without a plan. A contract that follows its plan reads them through it. As for the rate cards and
  # wallets, the copies send no event of their own. The caller holds the plan FOR SHARE, so that no
  # entitlement write on the plan lands in the middle of the copy.
  class MaterializeEntitlementsService < BaseService
    Result = BaseResult

    def initialize(contract:)
      @contract = contract
      super
    end

    def call
      return result if contract.sync_from_plan?

      ActiveRecord::Base.transaction do
        feature_ids = lock_features
        discard_entitlements
        entitlements = plan_entitlements.where(entitlement_feature_id: feature_ids).preload(values: :privilege).to_a
        copy(entitlements) if entitlements.any?
      end

      result
    end

    private

    attr_reader :contract

    delegate :organization, to: :contract

    def plan_entitlements
      Entitlement::Entitlement.where(organization:, catalog_plan_id: contract.catalog_plan_id).where.not(catalog_plan_id: nil)
    end

    # A delete of a feature or privilege holds the feature FOR UPDATE, then discards its entitlements: this
    # waits for it before touching any of them, or the two would deadlock, then reads what it left.
    # In the order of OwnerLockConcern: the plan, then its features by id.
    def lock_features
      entitlements = plan_entitlements.or(contract.entitlements)
      organization.features.where(id: entitlements.select(:entitlement_feature_id)).order(:id).lock("FOR SHARE").pluck(:id)
    end

    # update_all skips callbacks, so it sets updated_at itself.
    def discard_entitlements
      deleted_at = Time.current
      Entitlement::EntitlementValue.where(entitlement: contract.entitlements)
        .update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
      contract.entitlements.update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
    end

    def copy(entitlements)
      ids_by_feature_id = Entitlement::Entitlement.insert_all!( # rubocop:disable Rails/SkipsModelValidations
        entitlements.map do |entitlement|
          {organization_id: organization.id, contract_id: contract.id, entitlement_feature_id: entitlement.entitlement_feature_id}
        end,
        returning: %i[entitlement_feature_id id]
      ).rows.to_h

      values = entitlements.flat_map do |entitlement|
        entitlement.ordered_kept_values.map do |value|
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
