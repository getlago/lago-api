# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class RecomputeNextGrantAtService < ::BaseService
    Result = BaseResult[:credit_allocation]

    # A caller recomputing several allocations of one slice passes its card and that card's schedule,
    # so they are read once rather than per allocation.
    def initialize(credit_allocation:, floor: nil, after: nil, timestamp: Time.current, source_card: nil, schedule: nil)
      @credit_allocation = credit_allocation
      @floor = floor
      @after = after
      @timestamp = timestamp
      @source_card = source_card
      @schedule = schedule
      super
    end

    def call
      result.credit_allocation = credit_allocation
      return result unless credit_allocation.billing_cycle?

      next_grant_at = compute_next_grant_at
      if credit_allocation.next_grant_at != next_grant_at
        credit_allocation.update!(next_grant_at:)
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :credit_allocation, :floor, :after, :timestamp

    def contract
      @contract ||= @source_card&.contract || credit_allocation.catalog_wallet.contract
    end

    def compute_next_grant_at
      return unless contract.active? || contract.terminated?

      card = source_card
      return if card.nil? || card.rate_card.rates.to_a.empty?
      return contract_end unless card.starts_before_contract_end?

      schedule = @schedule || Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule
      next_cycle_start(schedule) || contract_end
    end

    def source_card
      @source_card ||= begin
        product_id = credit_allocation.product_filter&.product_id || credit_allocation.product_id

        contract.applied_rate_cards
          .for_slice(product_id, credit_allocation.product_filter_id)
          .order(:created_at, :id)
          .first
      end
    end

    def next_cycle_start(schedule)
      last_grant = credit_allocation.transactions.counted_grants.maximum(:source_cycle_started_at)
      # At the billing_cycles limit, every cycle started by the timestamp is passed, whatever the floor.
      bound = [after, (timestamp if limit_reached?)].compact.max
      exclusive = [last_grant, bound].compact.max
      stored = [credit_allocation.next_grant_at, floor].compact.min
      # The epoch precedes any first cycle, which starts at the card's local midnight, before contract.started_at.
      from = [[last_grant, stored].compact.max || Time.zone.at(0), bound].compact.max

      while (obligation = schedule.next_obligation(from:))
        cycle = obligation.cycle
        if obligation.coverage_started_at == cycle.started_at && (exclusive.nil? || cycle.started_at > exclusive)
          return cycle.started_at
        end

        from = cycle.ended_at
      end
    end

    def limit_reached?
      credit_allocation.billing_cycles.present? &&
        credit_allocation.transactions.counted_grants.count >= credit_allocation.billing_cycles
    end

    def contract_end
      ends_at = contract.billing_ends_at
      ends_at&.future? ? ends_at : nil
    end
  end
end
