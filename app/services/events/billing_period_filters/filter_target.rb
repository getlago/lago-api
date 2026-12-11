# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    FilterTarget = Data.define(:source) do
      def self.from_charge(charge:, filter: nil)
        new(source: Sources::Charge.new(charge:, filter:))
      end

      def self.from_billing_segment(billing_segment:, filter: nil)
        new(source: Sources::BillingSegment.new(billing_segment:, filter:))
      end

      delegate :billable_metric,
        :filter_match_values,
        :filter_precedence,
        :filter_index,
        :filter_values,
        :filters,
        :priced_from_within,
        :selected_filter,
        :target_key,
        :with_filter,
        to: :source
    end
  end
end
