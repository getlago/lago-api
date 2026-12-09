# frozen_string_literal: true

module Fees
  class ChargeService
    module Trackers
      # Price a contiguous Max/Latest run at its closing rate, including eventless closing segments.
      class CycleClosingUnits
        def initialize(maximum:, segments: [], timestamp: nil)
          @maximum = maximum
          @values = {}
          @counts = Hash.new(0)
          @pricing_actions = pricing_actions(BillingSegments::CompatibleRuns.for(segments, timestamp))
        end

        def apply_closing_values?(groups: [])
          @values.any? || groups.any? { |group| group.count.to_i.positive? }
        end

        def apply_carry_over? = false

        def carryover_variation? = false

        def aggregate_only?(segment) = @pricing_actions[segment] == :aggregate

        def each_closing_value(metered_item:, groups:)
          segment = metered_item.billing_segment
          # A grouped query with no observations may return a synthetic zero row.
          local = groups.select { |group| group.count.to_i.positive? }
          record_observations(segment, local)
          return if aggregate_only?(segment) || @values.empty?

          closing_counts = @counts if @pricing_actions[segment] == :close
          if BillingSegments::CompatibleRuns.group_keys(segment).empty?
            return yield(groups.first, @values.fetch(nil), nil, closing_counts&.fetch(nil))
          end

          local_by_key = local.index_by(&:grouped_by)
          (local_by_key.keys | @values.keys).each do |key|
            yield local_by_key[key], @values.fetch(key), key, closing_counts&.fetch(key)
          end
        end

        private

        def pricing_actions(runs)
          runs.each_with_object({}) do |run, actions|
            # Event-dependent Percentage options still use each segment's local observations.
            next if run.any? { |segment| event_dependent_percentage?(segment) }

            run.each { |segment| actions[segment] = :aggregate }
            actions[run.last] = :close
          end
        end

        def event_dependent_percentage?(segment)
          return false unless segment.rate.percentage?

          properties = segment.rate_properties
          return true if properties["per_transaction_min_amount"].present? || properties["per_transaction_max_amount"].present?

          %w[fixed_amount free_units_per_events free_units_per_total_aggregation].any? do |key|
            !BigDecimal((properties[key] || 0).to_s).zero?
          end
        end

        def record_observations(segment, groups)
          unless BillingSegments::CompatibleRuns.continues_run?(@previous_segment, segment)
            @values.clear
            @counts.clear
          end
          @previous_segment = segment

          groups.each do |group|
            key = group.grouped_by
            @counts[key] += group.count if @pricing_actions.key?(segment)
            previous_segment_closing_value = @values[key]
            @values[key] = if @maximum && previous_segment_closing_value
              [previous_segment_closing_value, group.aggregation].max
            else
              group.aggregation
            end
          end
        end
      end
    end
  end
end
