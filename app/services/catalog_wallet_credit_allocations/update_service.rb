# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class UpdateService < BaseService
    Result = BaseResult[:credit_allocation]

    def initialize(credit_allocation:, params:)
      @credit_allocation = credit_allocation
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "credit_allocation") unless credit_allocation

      Utils::ActivityLog.produce_after_commit(credit_allocation, activity_type(credit_allocation, "updated")) do
        changed = changed_immutable_attributes
        return result.validation_failure!(errors: changed.index_with { ["value_cannot_be_changed"] }) if changed.any?

        validation = ValidateParamsService.call(wallet:, params:, credit_allocation:)
        return result.fail_with_error!(validation.error) unless validation.success?

        ActiveRecord::Base.transaction do
          lock_wallet(wallet)
          return result unless result.success?

          credit_allocation.lock!
          return result.not_found_failure!(resource: "credit_allocation") if credit_allocation.discarded?

          # Each contract copies the template with its code. Freezing it with the first contract keeps one
          # code across the plan's contracts; a canceled contract keeps the code it was given.
          if plan_credit_allocation? && code_change_requested? && wallet.catalog_plan.attached_to_contracts?
            return result.single_validation_failure!(field: :code, error_code: "plan_locked")
          end

          credit_allocation.update!(validation.attributes)
          result.credit_allocation = credit_allocation
        end

        result
      end
    rescue ActiveRecord::RecordInvalid => e
      record_failure!(e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, "index_plan_wallet_credit_allocations_on_wallet_and_code" => :code)
    end

    private

    attr_reader :credit_allocation, :params

    def wallet
      @wallet ||= wallet_of(credit_allocation)
    end

    def plan_credit_allocation?
      credit_allocation.is_a?(PlanWalletCreditAllocation)
    end

    def code_change_requested?
      params.key?(:code) && params[:code] != credit_allocation.code
    end

    def changed_immutable_attributes
      immutable_values.select { |field, value| params.key?(field) && params[field] != value }.keys
    end

    def immutable_values
      values = {
        trigger: credit_allocation.trigger,
        product_code: credit_allocation.product_code,
        product_filter_code: credit_allocation.product_filter_code
      }
      if plan_credit_allocation?
        values
      else
        {code: credit_allocation.code, **values}
      end
    end
  end
end
