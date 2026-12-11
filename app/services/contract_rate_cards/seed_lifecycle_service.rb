# frozen_string_literal: true

module ContractRateCards
  # Starts a card's billing lifecycle from its contract: a card on the contract's
  # previous start day follows the new one, any other keeps its own start, never
  # before the contract's, and a card added to an active contract keeps the start
  # it was added with. The card keeps an anchor of its own or inherits the
  # contract's. The cursor starts at the first priced obligation, including overdue coverage when the contract
  # starts in the past, but none that ended before the card was added.
  class SeedLifecycleService < BaseService
    Result = BaseResult[:contract_rate_card]

    def initialize(contract_rate_card:, billing_anchor_date: nil, reset_billing_clock: true, previous_contract_start_date: nil)
      @contract_rate_card = contract_rate_card
      @billing_anchor_date = billing_anchor_date
      @reset_billing_clock = reset_billing_clock
      @previous_contract_start_date = previous_contract_start_date
      super
    end

    def call
      ActiveRecord::Base.transaction do
        previous_effective_date = contract_rate_card.effective_date
        lifecycle = contract_rate_card.contract.default_rate_card_lifecycle(billing_anchor_date:)
        contract_rate_card.update!(lifecycle.merge(effective_date: effective_date(lifecycle[:effective_date])))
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

    attr_reader :contract_rate_card, :billing_anchor_date, :reset_billing_clock, :previous_contract_start_date

    # Nothing keeps the date a card was sent with: a card moved to the contract's
    # start follows the contract from then on.
    def effective_date(contract_start_date)
      current = contract_rate_card.effective_date
      return current if contract_rate_card.added_to_active_contract_at
      return contract_start_date if current.nil? || current == previous_contract_start_date

      [current, contract_start_date].max
    end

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
