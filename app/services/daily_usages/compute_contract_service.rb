# frozen_string_literal: true

module DailyUsages
  # Records a contract's usage of a day, one daily usage per metered rate card, as
  # DailyUsages::ComputeService does for a subscription. Each card's day is on its billing timezone.
  class ComputeContractService < BaseService
    Result = BaseResult[:daily_usages]

    # The metered cards that share a billing timezone, on the day before the one starting there.
    CardDay = Data.define(:timezone, :usage_date, :cards)

    def initialize(contract:, timestamp:)
      @contract = contract
      @timestamp = timestamp
      super
    end

    def call
      # Different hourly jobs can cover the same card day.
      result.daily_usages = Customers::LockService.call!(customer_id: contract.customer_id, scope: :daily_usage) do
        days = card_days.reject { |day| terminated_before_usage_date?(day) }
        daily_usages = days.flat_map { |day| build_daily_usages(day) }

        daily_usages.each do |daily_usage|
          daily_usage.usage_diff = DailyUsages::ComputeDiffService.call!(daily_usage:).usage_diff
          daily_usage.save!
        end

        after_commit { cache_empty_card_days(days, daily_usages) } if days.any?
        daily_usages
      end.value

      result
    end

    private

    attr_reader :contract, :timestamp

    # A card without usage saves no row, so the dedup on existing rows would let the next runs
    # of the scheduling window compute it again.
    def cache_empty_card_days(days, daily_usages)
      recorded_card_ids = daily_usages.map(&:contract_rate_card_id).to_set
      days.each do |day|
        day.cards.reject { |card| recorded_card_ids.include?(card.id) }.each do |card|
          Rails.cache.write(card_cache_key(card, day.usage_date), true, expires_in: 3.days)
        end
      end
    end

    # Each card's day is on its own billing timezone, so cards of one contract can be on different
    # days. A card whose day was already recorded is left out, without holding back the others.
    def card_days
      metered_cards.group_by(&:applicable_billing_timezone).filter_map do |timezone, cards|
        usage_date = timestamp.in_time_zone(timezone).to_date - 1.day

        recorded_ids = contract.daily_usages
          .where(contract_rate_card_id: cards.map(&:id), usage_date:)
          .distinct
          .pluck(:contract_rate_card_id)
        cards = cards.reject do |card|
          recorded_ids.include?(card.id) || Rails.cache.exist?(card_cache_key(card, usage_date))
        end
        CardDay.new(timezone:, usage_date:, cards:) if cards.any?
      end
    end

    def metered_cards
      contract.applied_rate_cards
        .joins(rate_card: :product)
        .where(products: {product_type: Product::PRODUCT_TYPES[:metered]})
        .includes(contract: {customer: :billing_entity})
        .order(:id)
    end

    def build_daily_usages(day)
      rate_card_usages(day).filter_map do |rate_card_usage|
        rate_card_usage = with_usage_only(rate_card_usage)
        next if rate_card_usage.segments.empty?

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
    # its window across the rate change, and prices both segments in it.
    def rate_card_usages(day)
      day_start = day.usage_date.in_time_zone(day.timezone).beginning_of_day
      card_ids = day.cards.map(&:id).to_set

      current_usages(usage_timestamp(day)).select { |usage| card_ids.include?(usage.contract_rate_card.id) }.flat_map do |usage|
        usages = [usage]
        # Walk back each card's windows that started inside the day: the one before each of
        # them ended there, and is read at its last instant.
        while (boundary = usages.last.started_at) > day_start
          previous = current_usages(BillingSegment.inclusive_end(boundary))
            .find { |u| u.contract_rate_card.id == usage.contract_rate_card.id }
          break unless previous && previous.started_at < boundary

          usages << previous
        end
        usages
      end
    end

    def with_usage_only(rate_card_usage)
      segments = rate_card_usage.segments.filter_map do |segment|
        fees = segment.fees.select(&:non_zero?)
        segment.with(fees:) if fees.any?
      end

      rate_card_usage.with(segments:)
    end

    def current_usages(at)
      @current_usages ||= {}
      @current_usages[at] ||= Contracts::CurrentUsageService.call(
        contract:,
        timestamp: at,
        apply_taxes: false,
        filters: {product_type: Product::PRODUCT_TYPES[:metered]}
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
