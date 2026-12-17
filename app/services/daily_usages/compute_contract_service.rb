# frozen_string_literal: true

module DailyUsages
  # Records a contract's usage of a day, one daily usage per metered rate card, as
  # DailyUsages::ComputeService does for a subscription. Each card's day is on its billing timezone.
  class ComputeContractService < BaseService
    Result = BaseResult[:daily_usages]

    # The metered cards that share a billing timezone, on the day before the one starting there.
    CardDay = Data.define(:timezone, :usage_date, :cards)
    UsageRequest = Data.define(:day_started_at, :usages_by_card)

    def initialize(contract:, timestamp:)
      @contract = contract
      @timestamp = timestamp
      super
    end

    def call
      days = card_days.reject { |day| terminated_before_usage_date?(day) }
      result.daily_usages = []
      return result if days.empty?

      candidates_by_day = rate_card_usages_by_day(days).to_h do |day, usages|
        [day, build_daily_usages(day, usages)]
      end
      result.daily_usages = ContractLockService.call!(contract:) do
        candidates_by_day.flat_map { |day, candidates| persist_card_day(day, candidates) }
      end.value
      result
    end

    private

    attr_reader :contract, :timestamp

    def persist_card_day(day, candidates)
      # Another hourly job may have saved all of a card's windows while we read the events.
      recorded_ids = recorded_card_ids(day.cards, day.usage_date)
      daily_usages = candidates.reject { |daily_usage| recorded_ids.include?(daily_usage.contract_rate_card_id) }
      daily_usages.each do |daily_usage|
        daily_usage.usage_diff = DailyUsages::ComputeDiffService.call!(daily_usage:).usage_diff
        daily_usage.save!
      end

      recorded_ids.merge(daily_usages.map(&:contract_rate_card_id))
      empty_cards = day.cards.reject { |card| recorded_ids.include?(card.id) }
      after_commit { cache_empty_card_days(empty_cards, day.usage_date) } if empty_cards.any?
      daily_usages
    end

    # A card without usage saves no row to skip later runs of the scheduling window.
    def cache_empty_card_days(cards, usage_date)
      cards.each do |card|
        Rails.cache.write(card_cache_key(card, usage_date), true, expires_in: 3.days)
      end
    end

    # Each card's day is on its own billing timezone, so cards of one contract can be on different
    # days. A card whose day was already recorded is left out, without holding back the others.
    def card_days
      metered_cards.group_by(&:applicable_billing_timezone).filter_map do |timezone, cards|
        usage_date = timestamp.in_time_zone(timezone).to_date - 1.day

        recorded_ids = recorded_card_ids(cards, usage_date)
        cards = cards.reject do |card|
          recorded_ids.include?(card.id) || Rails.cache.exist?(card_cache_key(card, usage_date))
        end
        CardDay.new(timezone:, usage_date:, cards:) if cards.any?
      end
    end

    def recorded_card_ids(cards, usage_date)
      contract.daily_usages
        .where(contract_rate_card_id: cards.map(&:id), usage_date:)
        .distinct
        .pluck(:contract_rate_card_id).to_set
    end

    def metered_cards
      contract.applied_rate_cards
        .joins(rate_card: :product)
        .where(products: {product_type: Product::PRODUCT_TYPES[:metered]})
        .includes(contract: {customer: :billing_entity})
        .order(:id)
    end

    def build_daily_usages(day, rate_card_usages)
      rate_card_usages.filter_map do |rate_card_usage|
        rate_card_usage = rate_card_usage.with_usage_only
        next if rate_card_usage.fees.empty?

        DailyUsage.new(
          organization: contract.organization,
          customer: contract.customer,
          contract:,
          contract_rate_card: rate_card_usage.contract_rate_card,
          external_contract_id: contract.external_id,
          usage: ::V1::DailyUsages::RateCardUsageSerializer.new(rate_card_usage).serialize,
          from_datetime: rate_card_usage.started_at,
          to_datetime: rate_card_usage.ended_at,
          refreshed_at: timestamp,
          usage_date: day.usage_date
        )
      end
    end

    # Each card is read on the window open at the end of the usage date. On a card's billing day,
    # that is the window which just closed, so its last day is recorded here: a subscription
    # skips that day and leaves it to its periodic invoice, as its usage cache is not reliable
    # across the boundary, but contract usage is computed from the billing segment without that
    # cache. The next day reads the new window, whose diff restarts from its full usage.
    #
    # A segment-scoped card's window also ends inside the day when a rate takes effect then. Each
    # window aggregates from its own start, so the one that ended is read at its last instant too,
    # otherwise its events since the previous day would be in no row. A cycle-scoped card keeps
    # its window across the rate change.
    def rate_card_usages_by_day(days)
      requests = Hash.new { |hash, cutoff| hash[cutoff] = {} }
      usages_by_day = days.to_h do |day|
        usages_by_card = {}
        day_started_at = day.usage_date.in_time_zone(day.timezone).beginning_of_day
        cutoff = usage_timestamp(day)
        request = UsageRequest.new(day_started_at:, usages_by_card:)
        day.cards.each { |card| requests[cutoff][card.id] = request }
        [day, usages_by_card]
      end

      # Each window can only ask for an earlier cutoff. Latest first coalesces requests at the
      # same instant, even if they come from different days or steps of the walk.
      while (cutoff = requests.each_key.max)
        requests_by_card = requests.delete(cutoff)
        current_usages(cutoff, requests_by_card.keys.to_set).each do |usage|
          card_id = usage.contract_rate_card.id
          request = requests_by_card.fetch(card_id)
          usages = (request.usages_by_card[card_id] ||= [])
          next if usages.any? && usage.started_at >= usages.last.started_at

          usages << usage
          if usage.started_at > request.day_started_at
            requests[BillingSegment.inclusive_end(usage.started_at)][card_id] = request
          end
        end
      end

      # Keep the initial usage order within each day, and the newest window first for each card.
      usages_by_day.transform_values { |usages_by_card| usages_by_card.values.flatten(1) }
    end

    def current_usages(at, contract_rate_card_ids)
      Contracts::CurrentUsageService.call(
        contract:,
        timestamp: at,
        apply_taxes: false,
        filters: {product_type: Product::PRODUCT_TYPES[:metered]},
        contract_rate_card_ids:
      ).raise_if_error!.rate_card_usages
    end

    # A contract terminated during the day is read at its last instant: its schedule ends there.
    def usage_timestamp(day)
      end_of_day = day.usage_date.in_time_zone(day.timezone).end_of_day
      if contract.terminated_at
        [end_of_day, BillingSegment.inclusive_end(contract.terminated_at)].min
      else
        end_of_day
      end
    end

    # A contract ended by date is terminated at the local midnight after its last day, which is
    # the start of the next usage date and has nothing left to record.
    def terminated_before_usage_date?(day)
      contract.terminated? && contract.terminated_at <= day.usage_date.in_time_zone(day.timezone).beginning_of_day
    end

    def card_cache_key(card, usage_date)
      "daily_usages/contract_rate_card/#{card.id}/#{usage_date.iso8601}"
    end
  end
end
