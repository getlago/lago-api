# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    module Sources
      module FilterSource
        def filters
          load_filters
          # An empty filter has no constraints and would otherwise match every event.
          filter_owner.filters.reject { filter_values(it).empty? }
        end

        def filter_index
          load_filters
          filter_owner.filter_index { FilterIndex.new(self) }
        end

        def selected_filter
          filter
        end

        def filter_values(filter)
          filter.to_h_with_all_values
        end

        def filter_match_values(filter)
          filter.to_h
        end

        def filter_precedence(filter, at: nil)
          filter.precedence
        end

        # Filters rank the same over the whole window unless a source says otherwise.
        def precedence_windows(_filter)
          nil
        end

        private

        # Loaded on the owner, the filters and their index serve every later lookup on it, such as the
        # matching then the ignored filters of one pay-in-advance event.
        def load_filters
          return if filter_owner.association(:filters).loaded?

          ActiveRecord::Associations::Preloader.new(
            records: [filter_owner], associations: {filters: {values: :billable_metric_filter}}
          ).call
        end
      end
    end
  end
end
