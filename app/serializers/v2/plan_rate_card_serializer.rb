# frozen_string_literal: true

module V2
  class PlanRateCardSerializer < ModelSerializer
    timestamps :created_at, :updated_at, :deleted_at

    def serialize
      {
        lago_id: model.id,
        plan_code: model.catalog_plan.code,
        rate_card_code: model.rate_card.code,
        # Each filter of a product is its own card: these tell a plan's cards apart.
        product_code: model.rate_card.product.code,
        product_filter_code: model.rate_card.product_filter&.code,
        units: model.units,
        **(include?(:rate_phases) ? {rate_phases: rate_phases} : {})
      }
    end

    private

    def rate_phases
      model.rate_phases.order(:position).map do |phase|
        ::V2::RatePhaseSerializer.new(phase).serialize
      end
    end
  end
end
