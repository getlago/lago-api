# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class CreateService < BaseService
    Result = BaseResult[:credit_allocation]

    def initialize(params:, plan_wallet: nil, catalog_wallet: nil, emit_events: true)
      @wallet = plan_wallet || catalog_wallet
      @params = params
      @emit_events = emit_events
      super
    end

    def call
      return result.not_found_failure!(resource: "wallet") unless wallet

      ActiveRecord::Base.transaction do
        lock_wallet(wallet)
        return result unless result.success?

        # Validated under the wallet lock, and for a plan under the share lock of its rate cards,
        # so a rate card cannot be removed between the pricing check and the insert
        validation = ValidateParamsService.call(wallet:, params:)
        return result.fail_with_error!(validation.error) unless validation.success?

        result.credit_allocation = wallet.credit_allocations.create!(
          organization: wallet.organization,
          **validation.attributes
        )
        date_first_grant if wallet.is_a?(CatalogWallet) && wallet.organization.catalog_wallets_enabled?
      end

      if emit_events
        Utils::ActivityLog.produce_after_commit(result.credit_allocation, activity_type(wallet, "created")) { result }
      else
        result
      end
    rescue ActiveRecord::RecordInvalid => e
      record_failure!(e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(
        e,
        "index_catalog_wallet_credit_allocations_on_wallet_and_code" => :code,
        "index_catalog_wallet_credit_allocations_one_ongoing_balance" => :trigger,
        "index_plan_wallet_credit_allocations_on_wallet_and_code" => :code,
        "index_plan_wallet_credit_allocations_one_ongoing_balance" => :trigger
      )
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :wallet, :params, :emit_events

    # Activation catches up the cycles since the contract start; a credit allocation added later starts at the next one.
    def date_first_grant
      RecomputeNextGrantAtService.call!(credit_allocation: result.credit_allocation, floor: Time.current)
    end
  end
end
