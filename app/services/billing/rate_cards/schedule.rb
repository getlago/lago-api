# frozen_string_literal: true

module Billing
  module RateCards
    # Answers when a rate card bills its priced slices, grouped by cycle or by segment.
    class Schedule
      def initialize(
        rates:, terms:, phases:, starts_at:, anchor_date:, timezone:,
        ends_at: nil, termination_billing_at: nil, billable_metric: nil
      )
        @billable_metric = billable_metric
        @terms = terms
        @ends_at = ends_at
        # When to bill the final outstanding obligation, separately from when coverage ends.
        # Example: contract coverage ends Nov 10; termination happens Nov 15.
        # When continuing after earlier billing, the final operation bills on Nov 15,
        # but covers nothing beyond Nov 10.
        @termination_billing_at = termination_billing_at
        @walker = CycleWalker.new(rates:, phases:, starts_at:, anchor_date:, timezone:, ends_at:)
      end

      # Select by coverage, not by the instant the obligation falls due.
      def obligation_at(timestamp)
        cycle = walker.resume(timestamp)
        return unless cycle && (cycle.started_at...cycle.ended_at).cover?(timestamp)

        if terms.cycle_scope?
          obligations_for(cycle).find { |obligation| obligation.segment_at(timestamp) }
        elsif (segment = segment_at(cycle, timestamp))
          build_obligation(cycle:, window: segment, segments: [segment])
        end
      end

      # Select by priced coverage but keep the entire obligation, even for a partial-cycle preview.
      def each_obligation_overlapping(from:, to:)
        return if from > to

        walker.walk_to(to, from:).each do |cycle|
          obligations_for(cycle).each do |obligation|
            yield obligation if obligation.segments.any? { |segment| segment.started_at <= to && segment.ended_at > from }
          end
        end
      end

      def next_obligation(from:)
        raise ArgumentError, "from must be present" if from.nil?

        if terms.cycle_scope?
          obligations(from:).find { it.starts_on_or_after?(from) }
        else
          next_segment_obligation(from)
        end
      end

      def obligations_for_cycle(cycle_started_at)
        cycle = walker.resume(cycle_started_at)
        return [] unless cycle&.started_at == cycle_started_at

        obligations_for(cycle)
      end

      def obligations_due_by(timestamp, from:, after: nil)
        Enumerator.new do |yielder|
          billing_at = after
          obligations(from:).each do |obligation|
            next if after && !obligation.starts_on_or_after?(from)
            next unless obligation.segments.last.ended_at > from || obligation.billing_at == from

            billing_at = obligation.operation_billing_at(after: billing_at)
            break if billing_at > timestamp

            yielder.yield(obligation, billing_at)
          end
        end
      end

      private

      attr_reader :terms, :walker, :ends_at, :termination_billing_at, :billable_metric

      def first_priced_instant(from)
        [from, walker.ordered_rates.first.effective_from].compact.max
      end

      def segment_at(cycle, timestamp)
        Segments.at(cycle, timestamp:, rates: walker.ordered_rates, ordered: true)
      end

      def next_segment_obligation(from)
        timestamp = first_priced_instant(from)
        cycle = walker.resume(timestamp)
        return unless cycle

        segment = segment_at(cycle, [timestamp, cycle.started_at].max)
        # A caller inside a priced slice needs its successor, not a clipped slice.
        if segment.started_at < from
          timestamp = segment.ended_at
          cycle = walker.cycle_after(cycle) if timestamp == cycle.ended_at
          return unless cycle

          segment = segment_at(cycle, timestamp)
        end
        build_obligation(cycle:, window: segment, segments: [segment])
      end

      # Open-ended cards have no last cycle; unpriced cycles yield nothing.
      def obligations(from:)
        Enumerator.new do |yielder|
          cycle = walker.resume(first_priced_instant(from))

          while cycle
            obligations_for(cycle).each { yielder << it }
            cycle = walker.cycle_after(cycle)
          end
        end
      end

      def obligations_for(cycle)
        priced = Segments.within(cycle, rates: walker.ordered_rates, ordered: true).select(&:rate)
        return [] if priced.empty?

        if terms.cycle_scope?
          [build_obligation(cycle:, window: cycle, segments: priced)]
        else
          priced.map { |segment| build_obligation(cycle:, window: segment, segments: [segment]) }
        end
      end

      def build_obligation(cycle:, window:, segments:)
        billing_at = terms.obligation_billing_at_for(window:, segments:)
        Obligation.new(
          cycle:, segments:, billing_at:, terms:, billable_metric:,
          termination_billing_at: termination_date_for(billing_at)
        )
      end

      # Only the final natural billing date carries termination metadata; earlier closes stay unchanged.
      # Example: coverage ends Nov 10, but the contract is terminated Nov 15.
      # The final obligation keeps its Nov 10 billing_at and coverage end. If still outstanding
      # after a Nov 1 billing, Obligation#operation_billing_at projects its operation date to Nov 15.
      # Coverage already billed through Nov 10 must not become due again at termination.
      def termination_date_for(billing_at)
        termination_billing_at if ends_at && billing_at == ends_at
      end
    end
  end
end
