# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    class BillingSegmentsResolver < BaseResolver
      def initialize(billing_segments:, codes: nil, with_last_seen_at: true)
        @billing_segments = billing_segments
        @codes = codes&.to_set || Set.new
        @with_last_seen_at = with_last_seen_at
      end

      def filter_targets
        return {} if target_segments.empty?
        return {} if metric_codes_by_contract_id.empty?

        ActiveRecord::Associations::Preloader.new(
          records: target_segments.map { |segment| filter_target_for(segment).billable_metric },
          associations: :filters
        ).call

        # Event stores are scoped to a contract's external_id, so combinations must only
        # be matched against targets from that contract, even when products share a code.
        # For example, Contract A and Contract B can both use product "api_calls", while
        # only A has a {region: "eu"} event. Matching A's combinations against B would
        # incorrectly add A's filter bucket and last_seen_at to B's target.
        result = recurring_event_filter_targets

        contracts.each do |contract|
          combinations = event_values_with_history_for(contract_id: contract.id) do |**options|
            event_store_for(contract).distinct_codes_and_property_combinations(
              filter_keys: billable_metric_filter_keys_by_contract.fetch(contract.id, []),
              **options
            )
          end

          event_codes = combinations.map(&:first).to_set
          # Segments of one product share its target key and filters, so their matches are identical.
          contract_targets = segments_by_contract.fetch(contract.id, []).select do |target|
            event_codes.include?(target.billable_metric_code)
          end.uniq(&:target_key)

          filter_targets_from_combinations(
            combinations:,
            targets: contract_targets,
            result:
          )
        end

        result
      end

      private

      attr_reader :billing_segments, :codes, :with_last_seen_at

      def organization
        @organization ||= target_segments.first.organization
      end

      def filter_target_for(billing_segment)
        @filter_targets ||= {}.compare_by_identity
        @filter_targets[billing_segment] ||= Events::BillingPeriodFilters::FilterTarget.from_billing_segment(billing_segment:)
      end

      def target_segments
        @target_segments ||= begin
          segments = supplied_billing_segments
          segments.select do |segment|
            segment.billable_metric_code && (codes.blank? || codes.include?(segment.billable_metric_code))
          end
        end
      end

      def supplied_billing_segments
        segments = billing_segments.to_a
        raise ArgumentError, "billing_segments must contain in-memory BillingSegment objects" unless segments.all? { |item| item.is_a?(BillingSegment) }

        segments
      end

      def event_values_with_history_for(contract_id:)
        recurring_codes = recurring_metric_codes_by_contract_id.fetch(contract_id, [])
        non_recurring_metric_codes = metric_codes_for(contract_id:) - recurring_codes

        values = yield(codes: non_recurring_metric_codes, with_last_seen_at:)

        if recurring_codes.any?
          values += yield(codes: recurring_codes, include_all_history: true, with_last_seen_at:)
        end

        values
      end

      def metric_codes_for(contract_id:)
        @metric_codes_by_contract ||= {}
        @metric_codes_by_contract[contract_id] ||= codes.presence || metric_codes_by_contract_id.fetch(contract_id, [])
      end

      def metric_codes_by_contract_id
        @metric_codes_by_contract_id ||= target_segments.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |segment, grouped|
          grouped[segment.contract_id] << segment.billable_metric_code
        end.transform_values!(&:uniq)
      end

      def recurring_metric_codes_by_contract_id
        @recurring_metric_codes_by_contract_id ||= target_segments.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |segment, grouped|
          metric = filter_target_for(segment).billable_metric
          grouped[segment.contract_id] << metric.code if metric.recurring?
        end.transform_values!(&:uniq)
      end

      def current_recurring_targets
        @current_recurring_targets ||= target_segments
          .select { |segment| filter_target_for(segment).billable_metric.recurring? }
          .uniq(&:target_key)
      end

      def period_start
        @period_start ||= target_segments.map(&:started_at).min
      end

      def billable_metric_filter_keys_by_contract
        @billable_metric_filter_keys_by_contract ||= target_segments.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |segment, grouped|
          metric = filter_target_for(segment).billable_metric
          grouped[segment.contract_id].concat(metric.filters.map(&:key))
        end.transform_values!(&:uniq)
      end

      def event_store_for(contract)
        @event_stores ||= {}
        @event_stores[contract.id] ||= begin
          contract_segments = segments_by_contract[contract.id]
          Events::Stores::StoreFactory.new_instance(
            organization:,
            billing_context: Billing::Context.from(contract:),
            boundaries: {
              from_datetime: contract_segments.map(&:usage_started_at).min,
              to_datetime: contract_segments.map(&:ended_at).max
            }
          )
        end
      end

      def segments_by_contract
        @segments_by_contract ||= target_segments.group_by(&:contract_id)
      end

      def contracts
        @contracts ||= target_segments.map(&:contract).uniq
      end
    end
  end
end
