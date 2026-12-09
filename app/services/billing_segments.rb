# frozen_string_literal: true

module BillingSegments
  EMPTY_CYCLE_USAGE_TRACKER = Data.define do
    def apply_closing_values?(groups: []) = false
    def apply_carry_over? = false
    def carryover_variation? = false
    def aggregate_only?(_segment) = false
    def empty? = true
  end.new

  module CompatibleRuns
    def self.for(segments, timestamp)
      reached(segments, timestamp).chunk_while { |previous, segment| continues_run?(previous, segment) }
    end

    # Accepts inclusive-ended billing segments or their usage wrappers.
    def self.closing_segments_at(segments, timestamp = nil)
      closing = self.for(segments, timestamp).map(&:last)
      last = closing.last

      if timestamp && (!last || timestamp >= BillingSegment.exclusive_end(last.ended_at))
        []
      else
        closing
      end
    end

    def self.reached(segments, timestamp)
      timestamp ? segments.take_while { |segment| segment.started_at <= timestamp } : segments
    end

    def self.continues_run?(previous, segment)
      !previous.nil? && BillingSegment.exclusive_end(previous.ended_at) == segment.started_at &&
        group_keys(previous) == group_keys(segment)
    end

    def self.group_keys(segment)
      Array(segment.rate_properties["pricing_group_keys"]).uniq.sort
    end
  end
end
