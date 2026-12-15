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

      changed = changed_immutable_attributes
      return result.validation_failure!(errors: changed.index_with { ["value_cannot_be_changed"] }) if changed.any?

      validation = ValidateParamsService.call(catalog_wallet: credit_allocation.catalog_wallet, params:, credit_allocation:)
      return result.fail_with_error!(validation.error) unless validation.success?

      ActiveRecord::Base.transaction do
        lock_wallet(credit_allocation.catalog_wallet)
        return result unless result.success?

        credit_allocation.lock!
        return result.not_found_failure!(resource: "credit_allocation") if credit_allocation.discarded?

        # Opened under the lock: a change another request saved before it stays out of this log.
        Utils::ActivityLog.produce_after_commit(credit_allocation, "contract_wallet_credit_allocation.updated") do
          credit_allocation.update!(validation.attributes)
          if credit_allocation.saved_change_to_billing_cycles? && credit_allocation.organization.catalog_wallets_enabled?
            recompute_next_grant_at
          end
          result.credit_allocation = credit_allocation
          result
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      record_failure!(e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :credit_allocation, :params

    # Cycles passed at the previous limit stay passed: a raised limit resumes at the next cycle start.
    def recompute_next_grant_at
      now = Time.current
      RecomputeNextGrantAtService.call!(credit_allocation:, floor: now, after: (now if previous_limit_reached?))
    end

    def previous_limit_reached?
      previous_limit = credit_allocation.billing_cycles_before_last_save
      previous_limit.present? && credit_allocation.transactions.counted_grants.count >= previous_limit
    end

    def changed_immutable_attributes
      immutable_values.select { |field, value| params.key?(field) && params[field] != value }.keys
    end

    def immutable_values
      {
        code: credit_allocation.code,
        trigger: credit_allocation.trigger,
        product_code: credit_allocation.product_code,
        product_filter_code: credit_allocation.product_filter_code
      }
    end
  end
end
