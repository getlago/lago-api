# frozen_string_literal: true

module UsageMonitoring
  module ContractAlerts
    # The value of a lifetime alert: the periods billed on every contract of its external id, combined with the open
    # period the contract interval reads. Each card slice, keyed by product and filter, combines its own periods,
    # then the slices add up.
    class LifetimeValueService < BaseService
      Result = BaseResult[:value]

      Period = Data.define(:started_at, :units, :events_count)

      COUNTED_INVOICE_STATUSES = Invoice::STATUS.values_at(:draft, :finalized, :generating, :pending).freeze
      SLICE = %w[rate_cards.product_id rate_cards.product_filter_id].freeze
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

        @open_cards = cards.group_by do |card_usage|
          rate_card = card_usage.contract_rate_card.rate_card
          [rate_card.product_id, rate_card.product_filter_id]
        end
        result.value = (alert.alert_type == "usage_amount") ? amount_value : units_value
        result
      end

      private

      attr_reader :alert, :usage, :open_cards

      def amount_value
        closed = closed_fees.group(:amount_currency).sum(:amount_cents)

        if closed.keys.all?(usage.contract.currency)
          open_value(BigDecimal(closed.values.sum))
        end
      end

      def units_value
        if metric.weighted_sum_agg?
          weighted_sum_value
        elsif metric.recurring?
          # A recurring metric carries its balance over renewals, so the open read holds it all
          open_value(BigDecimal(0))
        elsif metric.count_agg? || metric.sum_agg?
          open_value(BigDecimal(closed_fees.sum(:units)))
        elsif metric.max_agg?
          slice_values { |periods| periods.map(&:units).max }
        elsif metric.latest_agg?
          # The last value reported carries until the open window has an event
          slice_values { |periods| periods.select { it.events_count.positive? }.max_by(&:started_at)&.units }
        end
        # Lifetime units on a non-recurring unique count or a custom aggregation are refused at creation
      end

      def metric
        alert.product.billable_metric
      end

      def open_value(closed)
        open_cards.values.flatten.sum(closed) { alert.card_value(it) }
      end

      # A period's pricing groups add up before periods compare. Each open segment is read as a period: billing
      # closes a run of segments with the run's value, which its earlier segments carry up to their end.
      def slice_values
        closed = closed_periods
        (closed.keys | open_cards.keys).sum(BigDecimal(0)) do |slice|
          open = open_cards.fetch(slice, []).flat_map(&:segments)
          yield(closed.fetch(slice, []) + open) || 0
        end
      end

      def closed_periods
        closed_fees
          .group(*SLICE, CHARGES_FROM)
          .order(*SLICE, Arel.sql(CHARGES_FROM))
          .pluck(*SLICE, Arel.sql(CHARGES_FROM), Arel.sql("SUM(fees.units)"), Arel.sql("SUM(fees.events_count)"))
          .group_by { |product_id, product_filter_id, *| [product_id, product_filter_id] }
          .transform_values do |rows|
            rows.map { |*, started_at, units, events_count| Period.new(started_at:, units:, events_count: events_count.to_i) }
          end
      end

      # Weighted-sum units are an average over the days billing divided by, so a period weighs units × those days,
      # read on the scale of the open period. A filter card no longer in force has no open period to read it on.
      def weighted_sum_value
        closed = closed_unit_days
        open_cards.sum(BigDecimal(0)) do |slice, card_usages|
          card_usages.sum(closed.fetch(slice, 0) / open_days(card_usages.first)) { alert.card_value(it) }
        end
      end

      def open_days(card_usage)
        obligation = card_usage.obligation
        days_billing_divided_by(card_usage.contract_rate_card, obligation.cycle_duration_in_days, obligation.cycle_coverage_window) ||
          card_usage.segments.last.billing_segment.duration_in_days
      end

      def closed_unit_days
        rows = closed_fees
          .joins(
            "LEFT JOIN billing_operations ON billing_operations.invoice_id = fees.invoice_id " \
            "AND billing_operations.contract_rate_card_id = fees.contract_rate_card_id " \
            "AND #{CHARGES_FROM} >= billing_operations.coverage_started_at " \
            "AND #{CHARGES_FROM} < billing_operations.coverage_ended_at"
          )
          .group(*SLICE, "fees.contract_rate_card_id", "billing_operations.id", CHARGES_DURATION)
          .order(*SLICE, "fees.contract_rate_card_id", "billing_operations.id", Arel.sql(CHARGES_DURATION))
          .pluck(
            *SLICE, "fees.contract_rate_card_id", "billing_operations.cycle_duration_in_days",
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

      def closed_fees
        contract_ids = alert.organization.contracts.where(external_id: alert.contract_external_id).select(:id)
        fees = alert.organization.fees
          .joins(contract_rate_card: :rate_card)
          .left_joins(:invoice)
          .where(fee_type: :product, true_up_parent_fee_id: nil, contract_id: contract_ids)
          .where("fees.invoice_id IS NULL OR invoices.status IN (?)", COUNTED_INVOICE_STATUSES)

        before_open_windows(in_scope(fees))
      end

      def in_scope(fees)
        if alert.product_filter_id
          fees.where(rate_cards: {product_id: alert.product_id, product_filter_id: alert.product_filter_id})
        elsif alert.product_id
          fees = fees.where(rate_cards: {product_id: alert.product_id})
          alert.with_product_filters ? fees : fees.where(rate_cards: {product_filter_id: nil})
        else
          fees.joins(contract_rate_card: {rate_card: :product}).where(products: {product_type: Product::PRODUCT_TYPES[:metered]})
        end
      end

      # The open read already counts the fees from its window's start on, such as those paid in advance for its
      # events. A slice with no card in force has no open window.
      def before_open_windows(fees)
        return fees if open_cards.empty?

        windows = open_cards.map do |(product_id, product_filter_id), card_usages|
          started_at = card_usages.map(&:started_at).min.utc.iso8601(6)
          ApplicationRecord.sanitize_sql_array(["(?::uuid, ?::uuid, ?::timestamptz)", product_id, product_filter_id, started_at])
        end

        fees
          .joins(
            "LEFT JOIN (VALUES #{windows.join(", ")}) AS open_windows (product_id, product_filter_id, started_at) " \
            "ON open_windows.product_id = rate_cards.product_id " \
            "AND open_windows.product_filter_id IS NOT DISTINCT FROM rate_cards.product_filter_id"
          )
          .where("open_windows.started_at IS NULL OR #{CHARGES_FROM} < open_windows.started_at")
      end
    end
  end
end
