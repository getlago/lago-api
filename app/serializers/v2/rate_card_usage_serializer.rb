# frozen_string_literal: true

module V2
  class RateCardUsageSerializer < ModelSerializer
    timestamps :from_datetime, :to_datetime

    def serialize
      totals = model.quantity_totals

      {
        rate_card_code: rate_card.code,
        rate_card_name: rate_card.name,
        product_code: product.code,
        product_name: product.name,
        product_category_code: product.product_category&.code,
        product_category_name: product.product_category&.name,
        product_filter_code: product_filter&.code,
        product_filter_name: product_filter&.name,
        invoice_display_name: (product_filter || product).invoice_name,
        product_type: product.product_type,
        billable_metric_code: product.billable_metric&.code,
        billing_timing: rate_card.billing_timing,
        rate_phase_code: model.rate_phase&.code,
        rate_phase_name: model.rate_phase&.name,
        rate_source: model.rate_source,
        units: totals.fetch(:units).to_s,
        events_count: totals.fetch(:events_count),
        amount_cents: model.amount_cents,
        segments: model.segments.map { |segment| ::V2::RateCardUsageSegmentSerializer.new(segment, nested_options).serialize }
      }
    end

    private

    def from_datetime = model.started_at

    def to_datetime = model.ended_at

    def rate_card
      model.contract_rate_card.rate_card
    end

    def product
      rate_card.product
    end

    def product_filter
      rate_card.product_filter
    end
  end
end
