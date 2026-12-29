# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    # An ignored filter maps property keys to the values whose events a bucket leaves out. One that
    # takes precedence only during parts of the window also holds, under WITHIN_KEY, those parts as
    # [from, to) pairs, `to` nil for the window's end: its clause only leaves out the events inside
    # one of them. A Symbol, so it never collides with a property key, and kept in the hash so that
    # MinimizeIgnoredFiltersService merges and absorbs it as any other key: merging two lists of
    # parts keeps both, as the clauses' union does.
    module IgnoredFilter
      WITHIN_KEY = :__ignored_within

      def self.within(filter, windows)
        filter.merge(WITHIN_KEY => windows)
      end

      # The property conditions of the filter, and the parts of the window it applies in (nil for all).
      def self.split(filter)
        [filter.except(WITHIN_KEY), filter[WITHIN_KEY]]
      end
    end
  end
end
