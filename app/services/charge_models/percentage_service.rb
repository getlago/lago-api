# frozen_string_literal: true

module ChargeModels
  class PercentageService < ChargeModels::BaseService
    protected

    def compute_amount
      # Max aggregation does not provide running totals for free units.
      # Use per-event aggregation for its free units, even without transaction min/max amounts.
      return transaction_pricing[:amount] if should_apply_min_max? || maximum_pricing?

      compute_percentage_amount + compute_fixed_amount
    end

    def compute_projected_amount
      current_amount = compute_amount
      return BigDecimal(0) if current_amount.zero? || period_ratio.nil? || period_ratio.zero?

      current_amount / BigDecimal(period_ratio.to_s)
    end

    def amount_details
      paid_units = units - free_units_value
      paid_units = 0 if paid_units.negative?
      free_events = if aggregation_result.count >= free_units_count
        free_units_count
      else
        aggregation_result.count
      end
      paid_events = aggregation_result.count - free_events

      {
        units: BigDecimal(units).to_s,
        free_units: BigDecimal(free_units_value).to_s,
        free_events:,
        paid_units: BigDecimal(paid_units).to_s,
        rate:,
        per_unit_total_amount: compute_percentage_amount,
        paid_events:,
        fixed_fee_unit_amount: paid_events.positive? ? fixed_amount : BigDecimal(0),
        fixed_fee_total_amount: compute_fixed_amount.to_s,
        min_max_adjustment_total_amount: min_max_adjustment_total_amount.to_s
      }
    end

    def unit_amount
      total_units = aggregation_result.full_units_number || units
      return 0 if total_units.zero?

      compute_amount / total_units
    end

    def compute_percentage_amount
      return 0 if free_units_value > units

      (units - free_units_value) * rate / 100
    end

    def compute_fixed_amount
      if maximum_pricing?
        return (aggregation_result.count - free_units_count) * fixed_amount
      end

      return 0.0 if units.zero?
      return 0.0 if fixed_amount.nil?
      return 0.0 if free_units_count >= aggregation_result.count

      (aggregation_result.count - free_units_count) * fixed_amount
    end

    # TODO: add memoization as this method is being called 4 times in the class
    # TODO: resect properties[:exclude_event] flag
    def free_units_value
      return transaction_pricing[:free_units] if maximum_pricing?

      return 0 if last_running_total.zero?
      if free_units_per_events > 0 && free_units_per_events < (aggregation_result.options[:running_total]&.count || 0)
        return aggregation_result.options[:running_total][free_units_per_events - 1]
      end
      return last_running_total if free_units_per_total_aggregation.zero?
      return last_running_total if last_running_total <= free_units_per_total_aggregation

      free_units_per_total_aggregation
    end

    def free_units_count
      return transaction_pricing[:free_events] if maximum_pricing?

      [
        free_units_per_events,
        aggregation_result.options[:running_total]&.count { |e| e < free_units_per_total_aggregation } || 0
      ].excluding(0).min || 0
    end

    def last_running_total
      @last_running_total ||= aggregation_result.options[:running_total]&.last || 0
    end

    def free_units_per_total_aggregation
      @free_units_per_total_aggregation ||= BigDecimal(properties["free_units_per_total_aggregation"] || 0)
    end

    def free_units_per_events
      @free_units_per_events ||= properties["free_units_per_events"].to_i
    end

    # NOTE: FE divides percentage rate with 100 and sends to BE.
    def rate
      BigDecimal(properties["rate"].to_s)
    end

    def fixed_amount
      @fixed_amount ||= BigDecimal((properties["fixed_amount"] || 0).to_s)
    end

    def per_transaction_max_amount?
      properties["per_transaction_max_amount"].present?
    end

    def per_transaction_min_amount?
      properties["per_transaction_min_amount"].present?
    end

    def per_transaction_max_amount
      BigDecimal(properties["per_transaction_max_amount"])
    end

    def per_transaction_min_amount
      BigDecimal(properties["per_transaction_min_amount"])
    end

    def should_apply_min_max?
      return false unless License.premium?

      per_transaction_max_amount? || per_transaction_min_amount?
    end

    def closing_maximum?
      !aggregation_result.closing_units.nil?
    end

    def maximum_pricing?
      # Local and carried maxima share allowance handling; neither supplies running totals.
      (closing_maximum? || aggregation_result.aggregator.is_a?(BillableMetrics::Aggregations::MaxService)) &&
        (should_apply_min_max? || free_units_per_events.positive? || free_units_per_total_aggregation.positive?)
    end

    def events_values
      # NOTE: when performing aggregation for pay in advance, we have to ignore the current event
      #       for computing the diff between event included and excluded
      #       see app/services/charges/apply_pay_in_advance_charge_model_service.rb:18
      options = {
        exclude_event: properties[:exclude_event],
        include_event_value: properties[:include_event_value],
        grouped_by_values: grouped_by
      }
      # Keep the closing units on the event that produced the segment's maximum.
      # For events [-3, 0] and closing units of 10, per-event aggregation is [0, 10].
      options[:closing_units] = units if closing_maximum?

      aggregation_result.aggregator.per_event_aggregation(**options).event_aggregation
    end

    def transaction_pricing
      # Reuse free_units and free_events in amount_details instead of counting them as min/max adjustments.
      return @transaction_pricing if defined?(@transaction_pricing)

      pricing = {amount: BigDecimal(0), free_units: BigDecimal(0), free_events: 0}
      if closing_maximum? && aggregation_result.count.zero?
        # Apply free units per total aggregation to closing units without adding an event or fixed amount.
        # For closing units 10, free units 5 and rate 10%, the amount is 0.50.
        if units.positive?
          pricing[:free_units] = [units, free_units_per_total_aggregation].min
          # Keep the same free-unit threshold as per-event pricing.
          # With 10 closing units, 10 free units still apply the minimum amount; 11 free units charge zero.
          if free_units_per_total_aggregation <= units
            pricing[:amount] = apply_min_max((units - pricing[:free_units]) * rate / 100)
          end
        end
      else
        weighted_sum = aggregation_result.aggregator.is_a?(BillableMetrics::Aggregations::WeightedSumService)
        remaining_free_events = free_units_per_events
        remaining_free_amount = free_units_per_total_aggregation

        events_values.each do |value|
          if remaining_free_events.positive? || remaining_free_amount.positive?
            remaining_free_events -= 1

            if !remaining_free_amount.positive? || remaining_free_amount > value
              remaining_free_amount -= value if remaining_free_amount.positive?
              pricing[:free_units] += value
              pricing[:free_events] += 1
              next
            end

            pricing[:free_units] += remaining_free_amount
            value -= remaining_free_amount
            remaining_free_amount = 0
            remaining_free_events = 0
          end

          amount = value * rate / 100 + fixed_amount
          pricing[:amount] += (weighted_sum && value.negative?) ? amount : apply_min_max(amount)
        end

        if weighted_sum
          # Opening usage is not a transaction and is independent of metric rounding.
          opening_units = aggregation_result.options.fetch(:weighted_opening_units, 0)
          pricing[:amount] += opening_units * rate / 100
        end
      end

      @transaction_pricing = pricing
    end

    def apply_min_max(amount)
      # Free-unit calculations also reach this method when transaction min/max amounts do not apply.
      return amount unless should_apply_min_max?

      return per_transaction_min_amount if per_transaction_min_amount? && amount < per_transaction_min_amount
      return per_transaction_max_amount if per_transaction_max_amount? && amount > per_transaction_max_amount

      amount
    end

    def min_max_adjustment_total_amount
      return BigDecimal(0) unless should_apply_min_max?

      BigDecimal(transaction_pricing[:amount] - compute_percentage_amount - compute_fixed_amount)
    end
  end
end
