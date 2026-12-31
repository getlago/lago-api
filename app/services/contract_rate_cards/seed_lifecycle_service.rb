# frozen_string_literal: true

module ContractRateCards
  # Starts a card's billing lifecycle from its contract, in the card's own timezone:
  # a card on the contract's previous start day follows the new one, any other keeps
  # its own start, never before the contract's. The card keeps an anchor of its own
  # or inherits the contract's. The cursor starts at the first priced obligation,
  # including overdue coverage when the card starts in the past.
  class SeedLifecycleService < BaseService
    Result = BaseResult[:contract_rate_card]

    def initialize(contract_rate_card:, billing_anchor_date: nil, start_day_floor: nil, reset_billing_clock: true,
      previous_contract_started_at: nil)
      @contract_rate_card = contract_rate_card
      @billing_anchor_date = billing_anchor_date
      @start_day_floor = start_day_floor
      @reset_billing_clock = reset_billing_clock
      @previous_contract_started_at = previous_contract_started_at
      super
    end

    def call
      ActiveRecord::Base.transaction do
        previous_effective_date = contract_rate_card.effective_date
        contract_rate_card.update!(lifecycle_attributes)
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

    attr_reader :contract_rate_card, :billing_anchor_date, :start_day_floor, :reset_billing_clock,
      :previous_contract_started_at

    def lifecycle_attributes
      contract = contract_rate_card.contract
      timezone = contract_rate_card.applicable_billing_timezone
      attributes = contract.default_rate_card_lifecycle(billing_anchor_date:, timezone:)
      day = attributes.fetch(:effective_date)
      if start_day_floor
        # A date edit must not open the card before the start of the day the customer entered.
        day = day.next_day if day.in_time_zone(timezone) < start_day_floor
      elsif contract_rate_card.starts_on_next_billing_day?(contract.started_at)
        day = contract_rate_card.effective_date
      end
      attributes.merge(effective_date: effective_date(day, timezone))
    end

    # Nothing keeps the date a card was sent with: a card moved to the contract's
    # start follows the contract from then on. A legacy card without a stored timezone
    # has no date of its own: it was seeded on the contract's start.
    def effective_date(contract_start_day, timezone)
      current = contract_rate_card.effective_date
      if current.nil? || contract_rate_card.billing_timezone.nil? || on_previous_contract_start?(current, timezone)
        return contract_start_day
      end

      [current, contract_start_day].max
    end

    def on_previous_contract_start?(current, timezone)
      return false unless previous_contract_started_at

      current == previous_contract_started_at.in_time_zone(timezone).to_date ||
        contract_rate_card.starts_on_next_billing_day?(previous_contract_started_at)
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
