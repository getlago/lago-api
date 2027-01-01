# frozen_string_literal: true

module UsageMonitoring
  module ContractAlerts
    # The value of a lifetime alert: the closed periods, billed on every contract the customer had with its external id,
    # combined with the current period that the contract interval reads. Each slice of cards, keyed by product and
    # filter, combines its own periods, then the slices add up.
    class LifetimeValueService < BaseService
      Result = BaseResult[:value]

      ClosedPeriod = Data.define(:usage_started_at, :units, :events_count)

      COUNTED_INVOICE_STATUSES = Invoice::STATUS.values_at(:draft, :finalized, :closed, :generating, :pending, :failed).freeze
      SLICE_COLUMNS = %w[rate_cards.product_id rate_cards.product_filter_id].freeze
      CHARGES_FROM = "(fees.properties->>'charges_from_datetime')::timestamptz"
      CHARGES_DURATION = "(fees.properties->>'charges_duration')::integer"

      def initialize(alert:, usage:)
        @alert = alert
        @usage = usage
        super
      end

      def call
        cards = alert.cards_in_scope(usage)
        return result if alert.product_id && cards.empty?

        @current_cards_by_slice = cards.group_by do |card_usage|
          rate_card = card_usage.contract_rate_card.rate_card
          [rate_card.product_id, rate_card.product_filter_id]
        end
        result.value = (alert.alert_type == "usage_amount") ? lifetime_amount_cents : lifetime_units
        result
      end

      private

      attr_reader :alert, :usage, :current_cards_by_slice

      def lifetime_amount_cents
        closed = closed_fees.group(:amount_currency).sum(:amount_cents)

        if closed.keys.all?(usage.contract.currency)
          closed.values.sum + current_value
        end
      end

      def lifetime_units
        if metric.weighted_sum_agg?
          lifetime_weighted_units
        elsif metric.recurring?
          current_value
        elsif metric.count_agg? || metric.sum_agg?
          closed_fees.sum(:units) + current_value
        elsif metric.max_agg?
          sum_per_slice { |closed, current| (closed + current).map(&:units).max }
        elsif metric.latest_agg?
          # The last value reported carries over the periods without events
          sum_per_slice { |closed, current| (closed + current).select { it.events_count.positive? }.max_by(&:usage_started_at)&.units }
        end
      end

      def current_value
        current_cards_by_slice.values.flatten.sum(BigDecimal(0)) { alert.card_value(it) }
      end

      def closed_fees
        contract_ids = alert.organization.contracts
          .where(customer_id: usage.contract.customer_id, external_id: alert.contract_external_id).select(:id)
        fees = alert.organization.fees
          .joins(contract_rate_card: :rate_card)
          .left_joins(:invoice)
          .where(fee_type: :product, true_up_parent_fee_id: nil, contract_id: contract_ids)
          .where("fees.invoice_id IS NULL OR invoices.status IN (?)", COUNTED_INVOICE_STATUSES)

        before_current_periods(in_alert_scope(fees))
      end

      def in_alert_scope(fees)
        if alert.product_filter_id
          fees.where(rate_cards: {product_id: alert.product_id, product_filter_id: alert.product_filter_id})
        elsif alert.product_id
          fees = fees.where(rate_cards: {product_id: alert.product_id})
          alert.with_product_filters ? fees : fees.where(rate_cards: {product_filter_id: nil})
        else
          fees.joins(contract_rate_card: {rate_card: :product}).where(products: {product_type: Product::PRODUCT_TYPES[:metered]})
        end
      end

      # The current period already counts the contract's fees from its start on, such as those paid in advance for its
      # events. It counts no usage from before the contract's start, which only the contracts it replaced billed, even
      # on the same day. A slice with no card in force has no current period.
      def before_current_periods(fees)
        return fees if current_cards_by_slice.empty?

        current_periods = current_cards_by_slice.map do |(product_id, product_filter_id), card_usages|
          started_at = card_usages.map(&:started_at).min.utc.iso8601(6)
          ApplicationRecord.sanitize_sql_array(["(?::uuid, ?::uuid, ?::timestamptz)", product_id, product_filter_id, started_at])
        end

        fees
          .joins(
            "LEFT JOIN (VALUES #{current_periods.join(", ")}) AS current_periods (product_id, product_filter_id, started_at) " \
            "ON current_periods.product_id = rate_cards.product_id " \
            "AND current_periods.product_filter_id IS NOT DISTINCT FROM rate_cards.product_filter_id"
          )
          .where(
            "current_periods.started_at IS NULL OR #{CHARGES_FROM} < CASE WHEN fees.contract_id = :contract_id " \
            "THEN current_periods.started_at ELSE GREATEST(current_periods.started_at, :contract_started_at::timestamptz) END",
            contract_id: usage.contract.id, contract_started_at: usage.contract.started_at.utc.iso8601(6)
          )
      end

      # A period's pricing groups add up before periods compare. A contract and the one it replaced during the day keep
      # their own periods, though both open at midnight. Each current segment is read as a period: billing
      # closes a run of segments with the run's value, which its earlier segments carry up to their end.
      def sum_per_slice
        closed_periods = closed_periods_by_slice
        (closed_periods.keys | current_cards_by_slice.keys).sum(BigDecimal(0)) do |slice|
          current_segments = current_cards_by_slice.fetch(slice, []).flat_map(&:segments)
          yield(closed_periods.fetch(slice, []), current_segments) || 0
        end
      end

      def closed_periods_by_slice
        usage_from = "GREATEST(#{CHARGES_FROM}, contracts.started_at AT TIME ZONE 'UTC')"

        closed_fees.joins(:contract)
          .group(*SLICE_COLUMNS, "contracts.id", CHARGES_FROM)
          .order(*SLICE_COLUMNS, Arel.sql(usage_from), Arel.sql(CHARGES_FROM), "contracts.id")
          .pluck(*SLICE_COLUMNS, Arel.sql(usage_from), Arel.sql("SUM(fees.units)"), Arel.sql("SUM(fees.events_count)"))
          .group_by { |product_id, product_filter_id, *| [product_id, product_filter_id] }
          .transform_values do |rows|
            rows.map { |*, usage_started_at, units, events_count| ClosedPeriod.new(usage_started_at:, units:, events_count: events_count.to_i) }
          end
      end

      # Weighted-sum units are an average over the days they were divided by, so each period, the current one included,
      # weighs units × those days. A slice with no card in force is read on the scale of another card's period.
      def lifetime_weighted_units
        closed_unit_days = closed_unit_days_by_slice
        (closed_unit_days.keys | current_cards_by_slice.keys).sum(BigDecimal(0)) do |slice|
          card_usages = current_cards_by_slice.fetch(slice, [])
          current_unit_days = card_usages.sum(BigDecimal(0)) { alert.card_value(it) * current_days_divided_by(it) }
          scale = full_period_days(card_usages.first || current_cards_by_slice.values.first.first)

          (closed_unit_days.fetch(slice, 0) + current_unit_days) / scale
        end
      end

      def current_days_divided_by(card_usage)
        obligation = card_usage.obligation
        days_billing_divided_by(card_usage.contract_rate_card, obligation.cycle_duration_in_days, obligation.cycle_coverage_window) ||
          card_usage.segments.last.billing_segment.duration_in_days
      end

      # Not the cycle's own days: a contract that starts or ends inside a period cuts its cycle to a few days, which
      # would inflate the whole history.
      def full_period_days(card_usage)
        cycle = card_usage.obligation.cycle
        period = cycle.calendar.interval_containing(cycle.started_at)
        Billing::Days.between(period.begin, period.end, timezone: cycle.calendar.timezone)
      end

      def closed_unit_days_by_slice
        rows = closed_fees
          .joins(
            "LEFT JOIN billing_operations ON billing_operations.invoice_id = fees.invoice_id " \
            "AND billing_operations.contract_rate_card_id = fees.contract_rate_card_id " \
            "AND #{CHARGES_FROM} >= billing_operations.coverage_started_at " \
            "AND #{CHARGES_FROM} < billing_operations.coverage_ended_at"
          )
          .group(*SLICE_COLUMNS, "fees.contract_rate_card_id", "billing_operations.id", CHARGES_DURATION)
          .order(*SLICE_COLUMNS, "fees.contract_rate_card_id", "billing_operations.id", Arel.sql(CHARGES_DURATION))
          .pluck(
            *SLICE_COLUMNS, "fees.contract_rate_card_id", "billing_operations.cycle_duration_in_days",
            "billing_operations.coverage_started_at", "billing_operations.coverage_ended_at",
            Arel.sql(CHARGES_DURATION), Arel.sql("SUM(fees.units)")
          )
        cards = ContractRateCard.with_discarded.where(organization_id: alert.organization_id, id: rows.map(&:third))
          .includes(contract: :customer).index_by(&:id)

        rows.each_with_object(Hash.new(BigDecimal(0))) do |row, unit_days|
          product_id, product_filter_id, card_id, cycle_duration_in_days, started_at, ended_at, charges_duration, units = row
          days = (days_billing_divided_by(cards.fetch(card_id), cycle_duration_in_days, started_at...ended_at) if started_at)
          unit_days[[product_id, product_filter_id]] += units * (days || charges_duration)
        end
      end

      # The divisor of Fees::ChargeService::Sources::BillingSegment#aggregation_boundaries, nil where billing kept
      # each segment's own days. A weighted sum is never billed in advance.
      def days_billing_divided_by(contract_rate_card, cycle_duration_in_days, coverage)
        if metric.recurring? && cycle_duration_in_days
          cycle_duration_in_days
        elsif contract_rate_card.billing_scope_cycle?
          Billing::Days.between(coverage.begin, coverage.end, timezone: contract_rate_card.applicable_billing_timezone)
        end
      end

      def metric
        alert.product.billable_metric
      end
    end
  end
end
