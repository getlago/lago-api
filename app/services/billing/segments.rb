# frozen_string_literal: true

module Billing
  module Segments
    # Half-open coverage with the base catalog rate; phase overrides belong to the parent cycle.
    Slice = Data.define(:started_at, :ended_at, :rate)

    # Split the half-open window at each rate change, keeping unpriced periods with rate: nil.
    def self.within(window, rates:, ordered: false)
      rates = order_rates(rates) unless ordered
      started_at = window.started_at
      ended_at = window.ended_at
      index = next_rate_index(rates, started_at)
      current_rate = rate_before_index(rates, index)
      slices = []

      while index < rates.length
        rate = rates[index]
        effective_from = rate.effective_from
        break if effective_from >= ended_at

        # A tie is a single boundary priced by the first input rate at that instant.
        if effective_from > started_at
          slices << Slice.new(started_at:, ended_at: effective_from, rate: current_rate)
          started_at = effective_from
          current_rate = rate
        end
        index += 1
      end
      slices << Slice.new(started_at:, ended_at:, rate: current_rate)
    end

    # Find the whole priced slice covering the instant without constructing its neighbors.
    def self.at(window, timestamp:, rates:, ordered: false)
      return if timestamp < window.started_at || timestamp >= window.ended_at

      rates = order_rates(rates) unless ordered
      index = next_rate_index(rates, timestamp)
      rate = rate_before_index(rates, index)

      if rate
        Slice.new(
          started_at: [window.started_at, rate.effective_from].max,
          ended_at: [window.ended_at, rates[index]&.effective_from].compact.min,
          rate:
        )
      end
    end

    def self.order_rates(rates)
      rates.sort_by.with_index { |rate, index| [rate.effective_from, index] }
    end

    def self.next_rate_index(rates, timestamp)
      rates.bsearch_index { |rate| rate.effective_from > timestamp } || rates.length
    end

    def self.rate_before_index(rates, index)
      return if index.zero?

      rate = rates[index - 1]
      effective_from = rate.effective_from

      if index == 1 || rates[index - 2].effective_from != effective_from
        rate
      else
        rates.bsearch { |candidate| candidate.effective_from >= effective_from }
      end
    end

    private_class_method :order_rates, :next_rate_index, :rate_before_index
  end
end
