# frozen_string_literal: true

module CatalogWalletCreditAllocations
  # Sets the grant date of the billing-cycle allocations on the slice a card of an active contract
  # starts pricing, which activation left unset, and settles the grants already due.
  class RecomputeForRateCardService < ::BaseService
    Result = BaseResult[:credit_allocations]

    def initialize(contract_rate_card:)
      @contract_rate_card = contract_rate_card
      super
    end

    def call
      result.credit_allocations = []
      return result unless contract_rate_card.organization.catalog_wallets_enabled?

      credit_allocations = contract_rate_card.contract.billing_cycle_credit_allocations
        .naming_slice_of(contract_rate_card.rate_card)
        .order(:id)
        .to_a
      result.credit_allocations = credit_allocations
      return result if credit_allocations.empty?

      # The slice has no other card, so every allocation on it follows this one.
      schedule = if contract_rate_card.rate_card.rates.to_a.any? && contract_rate_card.starts_before_contract_end?
        Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      end
      credit_allocations.each do |credit_allocation|
        RecomputeNextGrantAtService.call!(credit_allocation:, source_card: contract_rate_card, schedule:)
      end

      now = Time.current
      credit_allocations.select { it.next_grant_at && it.next_grant_at <= now }.map(&:catalog_wallet_id).uniq.each do |catalog_wallet_id|
        CatalogWallets::SettleDueGrantsJob.perform_after_commit(catalog_wallet_id)
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :contract_rate_card
  end
end
