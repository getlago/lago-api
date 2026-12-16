# frozen_string_literal: true

module ContractRateCards
  # Starts a card's billing lifecycle from its contract: the card begins on the
  # contract's start day in its own timezone and keeps an anchor of its own or
  # inherits the contract's. The cursor starts at the first priced obligation, including
  # overdue coverage when the contract starts in the past.
  class SeedLifecycleService < BaseService
    Result = BaseResult[:contract_rate_card]

    def initialize(contract_rate_card:, billing_anchor_date: nil, start_day_floor: nil, reset_billing_clock: true)
      @contract_rate_card = contract_rate_card
      @billing_anchor_date = billing_anchor_date
      @start_day_floor = start_day_floor
      @reset_billing_clock = reset_billing_clock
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

    attr_reader :contract_rate_card, :billing_anchor_date, :start_day_floor, :reset_billing_clock

    def lifecycle_attributes
      contract = contract_rate_card.contract
      timezone = contract_rate_card.applicable_billing_timezone
      attributes = contract.default_rate_card_lifecycle(billing_anchor_date:, timezone:)
      day = attributes.fetch(:effective_date)
      if start_day_floor
        # A date edit must not open the card before the start of the day the customer entered.
        attributes[:effective_date] = day.next_day if day.in_time_zone(timezone) < start_day_floor
      elsif contract_rate_card.starts_on_next_billing_day?(contract.started_at)
        attributes[:effective_date] = contract_rate_card.effective_date
      end
      attributes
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
