# frozen_string_literal: true

module Contracts
  # Copies the plan's entitlements onto a contract that doesn't follow it. A contract that does reads them
  # through its plan. As for the rate cards and wallets, the copies send no event of their own. The caller
  # holds the plan FOR SHARE, so that no entitlement write on the plan lands in the middle of the copy.
  class MaterializeEntitlementsService < BaseService
    Result = BaseResult

    def initialize(contract:)
      @contract = contract
      super
    end

    def call
      return result if contract.catalog_plan.nil? || contract.sync_from_plan?

      ActiveRecord::Base.transaction do
        entitlements = plan_entitlements.where(entitlement_feature_id: lock_features).preload(values: :privilege).to_a
        copy(entitlements) if entitlements.any?
      end

      result
    end

    private

    attr_reader :contract

    delegate :organization, to: :contract

    def plan_entitlements
      contract.catalog_plan.entitlements
    end

    # A delete of a feature or privilege holds the feature FOR UPDATE and discards its entitlements: the copy
    # waits for it, then reads what it left. In the order of OwnerLockConcern: the plan, then its features by id.
    def lock_features
      organization.features.where(id: plan_entitlements.select(:entitlement_feature_id)).order(:id).lock("FOR SHARE").pluck(:id)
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
