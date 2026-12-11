# frozen_string_literal: true

module ContractRateCards
  # Starts a card's billing lifecycle from its contract: the card begins on the
  # contract's start day, or on its own when it was added to an active contract, and
  # keeps an anchor of its own or inherits the contract's. The cursor starts at
  # the first priced obligation, including overdue coverage when the contract
  # starts in the past, but none that ended before the card was added.
  class SeedLifecycleService < BaseService
    Result = BaseResult[:contract_rate_card]

    def initialize(contract_rate_card:, billing_anchor_date: nil, reset_billing_clock: true)
      @contract_rate_card = contract_rate_card
      @billing_anchor_date = billing_anchor_date
      @reset_billing_clock = reset_billing_clock
      super
    end

    def call
      ActiveRecord::Base.transaction do
        previous_effective_date = contract_rate_card.effective_date
        lifecycle = contract_rate_card.contract.default_rate_card_lifecycle(billing_anchor_date:)
        # A card added to an active contract keeps the start it was added with.
        lifecycle = lifecycle.except(:effective_date) if contract_rate_card.added_to_active_contract_at
        contract_rate_card.update!(lifecycle)
        sync_initial_term_date(previous_effective_date) if previous_effective_date != contract_rate_card.effective_date
        ResetBillingClockService.call!(contract_rate_card:) if reset_billing_clock
      end

      result.contract_rate_card = contract_rate_card
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :contract_rate_card, :billing_anchor_date, :reset_billing_clock

    def sync_initial_term_date(previous_effective_date)
      terms = contract_rate_card.terms
      term = if terms.loaded?
        terms.detect { it.effective_date == previous_effective_date }
      else
        terms.find_by(effective_date: previous_effective_date)
      end
      term&.update!(effective_date: contract_rate_card.effective_date)
    end
  end
end
