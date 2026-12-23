# frozen_string_literal: true

module PlanWallets
  # Edits a plan's wallet template. Contracts hold their own copy, so an edit reaches new contracts only.
  class UpdateService < BaseService
    include CatalogWallets::SettingsParams

    Result = BaseResult[:plan_wallet]

    def initialize(plan_wallet:, params:)
      @plan_wallet = plan_wallet
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "plan_wallet") unless plan_wallet

      if (field = malformed_param)
        return result.single_validation_failure!(field:, error_code: "value_is_invalid")
      end

      return unknown_tax_application_failure if params.key?(:tax_application) && !known_tax_application?

      ActiveRecord::Base.transaction do
        lock_wallet_for_update!(plan_wallet)
        return result.not_found_failure!(resource: "plan_wallet") if plan_wallet.discarded?

        # Each contract copies the template with its code. Freezing it with the first contract keeps one
        # code across the plan's contracts; a canceled contract keeps the code it was given.
        if code_change_requested? && catalog_plan.attached_to_contracts?
          return result.single_validation_failure!(field: :code, error_code: "plan_locked")
        end

        # Opened under the lock: a change another request saved before it stays out of this log.
        Utils::ActivityLog.produce_after_commit(plan_wallet, "plan_wallet.updated") do
          changes = update_settings!(plan_wallet)
          CatalogWallets::Webhooks.enqueue_after_commit("plan_wallet.updated", plan_wallet) if changes.any?

          result.plan_wallet = plan_wallet
          result
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, "index_plan_wallets_on_catalog_plan_id_and_code" => :code)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :plan_wallet, :params

    delegate :catalog_plan, to: :plan_wallet

    def code_change_requested?
      params.key?(:code) && params[:code] != plan_wallet.code
    end
  end
end
