# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    # An ignored filter maps property keys to the values whose events a bucket leaves out. One that
    # takes precedence only from inside the window also holds, under FROM_KEY, the instants it
    # applies from: its clause leaves out the events at or after the earliest. A Symbol, so it
    # never collides with a property key, and kept in the hash so that
    # MinimizeIgnoredFiltersService merges and absorbs it as any other key: merging two lists of
    # instants keeps the earliest, as the clauses' union does.
    module IgnoredFilter
      FROM_KEY = :__ignored_from

      def self.from(filter, at)
        filter.merge(FROM_KEY => [at])
      end

      # The property conditions of the filter, and the instant it applies from (nil for always).
      def self.split(filter)
        [filter.except(FROM_KEY), filter[FROM_KEY]&.min]
      end
    end
  end
end
