# frozen_string_literal: true

module CatalogPlans
  # Soft-deletes a catalog plan. A plan that contracts follow is frozen, so
  # deletion is blocked the same way pricing edits are — its contracts must be
  # migrated first. A contract that doesn't follow it holds its own copies and
  # keeps them. Otherwise its entitlements and their values are discarded,
  # its wallet templates and their credit allocations are removed before the
  # rate cards they name, and its plan rate cards (and their phases and
  # overrides) are torn down alongside it. Locks are taken in the order plan,
  # wallets, cards. The plan row is locked FOR UPDATE, which conflicts with the
  # key-share lock a contract insert or plan change takes on it, so a contract
  # being created on the plan is waited for before any wallet or card lock; it
  # also serializes with the entitlement writers.
  class DestroyService < BaseService
    include ::Entitlement::Concerns::OwnerLockConcern

    Result = BaseResult[:catalog_plan]

    def initialize(catalog_plan:)
      @catalog_plan = catalog_plan
      super
    end

    activity_loggable(
      action: "plan.deleted",
      record: -> { catalog_plan }
    )

    def call
      return result.not_found_failure!(resource: "plan") unless catalog_plan

      ActiveRecord::Base.transaction do
        lock_plan!(catalog_plan, lock: "FOR UPDATE")
        result.single_validation_failure!(field: :plan, error_code: "plan_locked").raise_if_error! if catalog_plan.synced_to_contracts?

        discard_entitlements
        catalog_plan.wallets.order(:id).each do |plan_wallet|
          PlanWallets::DestroyService.call!(plan_wallet:, emit_events: false)
        end
        catalog_plan.applied_rate_cards.to_a.each do |plan_rate_card|
          PlanRateCards::DestroyService.call!(plan_rate_card:, emit_events: false, check_credit_allocations: false)
        end
        catalog_plan.discard!
        SendWebhookJob.perform_after_commit("plan.deleted", catalog_plan)
      end

      result.catalog_plan = catalog_plan
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :catalog_plan

    # In batches, as a plan can hold many entitlements. update_all skips callbacks, so it sets updated_at itself.
    def discard_entitlements
      now = Time.current
      Entitlement::EntitlementValue.where(entitlement: catalog_plan.entitlements)
        .in_batches(of: 5000).update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
      catalog_plan.entitlements.in_batches(of: 5000).update_all(deleted_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
