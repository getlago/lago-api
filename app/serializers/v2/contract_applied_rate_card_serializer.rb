# frozen_string_literal: true

module V2
  class ContractAppliedRateCardSerializer < ModelSerializer
    timestamps :next_billing_at, :created_at, :updated_at, :deleted_at, :scheduled_units_effective_at
    expandable :rate_phases, serializer: ::V2::RatePhaseSerializer

    def self.collection_options(collection, options)
      options.merge(units_histories: ContractRateCards::UnitsHistory.for_display(collection.to_a))
    end

    def serialize
      {
        lago_id: model.id,
        external_contract_id: model.contract.external_id,
        rate_card_code: model.rate_card.code,
        product_code: model.rate_card.product.code,
        product_filter_code: model.rate_card.product_filter&.code,
        units: units_state.units,
        scheduled_units: units_state.scheduled_term&.units,
        effective_date: format_date(model.effective_date),
        billing_anchor_date: format_date(model.billing_anchor_date),
        billing_scope: model.billing_scope
      }
    end

    private

    def units_state
      @units_state ||= begin
        timestamp = model.units_display_time
        history = options[:units_histories]&.fetch(model.id) || ContractRateCards::UnitsHistory.for(model, from: timestamp)
        history.at(timestamp)
      end
    end

    def scheduled_units_effective_at
      units_state.scheduled_term&.starts_at
    end

    def rate_phases
      model.rate_phases.includes(:rate_override)
    end
  end
end
