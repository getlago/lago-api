# frozen_string_literal: true

module ContractRateCards
  class UnitsHistory
    ScheduledTerm = Data.define(:term, :starts_at) do
      delegate :units, :effective_date, :created_at, :id, to: :term
    end
    private_constant :ScheduledTerm

    State = Data.define(:units, :scheduled_term)
    private_constant :State

    def self.empty
      new(terms: [], changes: [], schedule: nil)
    end

    # Activation precedes any units changes, so only the preloaded terms apply.
    def self.initial(card, schedule:)
      return empty unless card.rate_card.product.fixed?

      new(terms: card.terms, changes: [], schedule:)
    end

    def self.for_display(cards)
      ActiveRecord::Associations::Preloader.new(records: cards, associations: [:organization, {contract: :customer}]).call
      cards.group_by(&:organization).each_with_object({}) do |(organization, records), histories|
        from = records.map(&:units_display_time).min
        histories.merge!(ContractRateCardUnitsHistoryQuery.call!(organization:, contract_rate_cards: records, from:).histories)
      end
    end

    def self.for(card, from: nil)
      ContractRateCardUnitsHistoryQuery.call!(organization: card.organization, contract_rate_cards: [card], from:).histories.fetch(card.id)
    end

    attr_reader :units_by_timestamp

    def initialize(terms:, changes:, schedule:)
      @scheduled_terms = resolve_scheduled_terms(terms, schedule)
      @units_by_timestamp = build_timeline(terms, changes).freeze
      @timestamps = units_by_timestamp.keys.freeze
    end

    def at(timestamp)
      State.new(units: units_at(timestamp), scheduled_term: scheduled_term_at(timestamp))
    end

    def units_at(timestamp)
      index = timestamps.bsearch_index { it > timestamp } || timestamps.size
      units_by_timestamp.fetch(timestamps[index - 1]) if index.positive?
    end

    def scheduled_term_at(timestamp)
      scheduled_terms.find { |scheduled_term| scheduled_term.starts_at > timestamp }
    end

    def pending_terms_at(timestamp)
      scheduled_terms.select { |scheduled_term| scheduled_term.starts_at > timestamp }.map(&:term)
    end

    private

    attr_reader :scheduled_terms, :timestamps

    def resolve_scheduled_terms(terms, schedule)
      return [] unless schedule

      resolved_terms = terms.filter_map do |term|
        next unless term.next_billing_cycle?

        starts_at = schedule.next_segment_start(after_date: term.effective_date)
        ScheduledTerm.new(term:, starts_at:) if starts_at
      end

      resolved_terms.sort_by { |scheduled_term| [scheduled_term.starts_at, scheduled_term.created_at, scheduled_term.id] }
    end

    def build_timeline(terms, changes)
      timeline = {}
      terms.each do |term|
        next unless term.current_billing_cycle?

        timeline[term.effective_at.utc] = term.units
      end

      scheduled_terms.each do |scheduled_term|
        timeline[scheduled_term.starts_at.utc] = scheduled_term.units
      end

      # An immediate change overrides dated units at the same instant.
      changes.each do |timestamp, units|
        timeline[timestamp.utc] = units
      end

      timeline.sort.to_h
    end
  end
end
