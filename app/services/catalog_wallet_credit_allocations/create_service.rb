# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class CreateService < BaseService
    Result = BaseResult[:credit_allocation]

    activity_loggable(
      action: "contract_wallet_credit_allocation.created",
      record: -> { result.credit_allocation },
      condition: -> { emit_events }
    )

    def initialize(catalog_wallet:, params:, emit_events: true)
      @catalog_wallet = catalog_wallet
      @params = params
      @emit_events = emit_events
      super
    end

    def call
      return result.not_found_failure!(resource: "contract_wallet") unless catalog_wallet

      ActiveRecord::Base.transaction do
        lock_wallet(catalog_wallet)
        return result unless result.success?

        # Validated under the contract lock, so a rate card cannot be removed between the pricing check and the insert
        validation = ValidateParamsService.call(catalog_wallet:, params:)
        return result.fail_with_error!(validation.error) unless validation.success?

        result.credit_allocation = catalog_wallet.credit_allocations.create!(
          organization: catalog_wallet.organization,
          **validation.attributes
        )
        date_first_grant if catalog_wallet.organization.catalog_wallets_enabled?
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      record_failure!(e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(
        e,
        "index_catalog_wallet_credit_allocations_on_wallet_and_code" => :code,
        "index_catalog_wallet_credit_allocations_one_ongoing_balance" => :trigger
      )
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :catalog_wallet, :params, :emit_events

    # Activation catches up the cycles since the contract start; a credit allocation added later starts at the next one.
    def date_first_grant
      RecomputeNextGrantAtService.call!(credit_allocation: result.credit_allocation, floor: Time.current)
    end
  end
end
