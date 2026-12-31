# frozen_string_literal: true

module Products
  class DestroyService < BaseService
    Result = BaseResult[:product]

    activity_loggable(
      action: "product.deleted",
      record: -> { product },
      condition: -> { emit_events }
    )

    def initialize(product:, emit_events: true)
      @product = product
      @emit_events = emit_events
      super
    end

    def call
      return result.not_found_failure!(resource: "product") unless product

      ActiveRecord::Base.transaction do
        # Checked once the cards are locked: until then, one can be attached. Cards before their rates,
        # as RateCards::DestroyService locks them.
        rate_card_ids = product.rate_cards.order(:id).lock.pluck(:id)
        if product.attached_to_plan_or_subscription?
          return result.single_validation_failure!(field: :product, error_code: "attached_to_plan_or_subscription")
        end

        discard_contract_alerts
        ProductFilterValue.where(product_filter_id: product.filters.ids).discard_all!
        product.filters.discard_all!
        RateCardRate.where(rate_card_id: rate_card_ids).discard_all!
        product.rate_cards.where(id: rate_card_ids).discard_all!
        product.discard!
        if emit_events
          SendWebhookJob.perform_after_commit("product.deleted", product)
        end
      end

      result.product = product
      result
    end

    private

    attr_reader :product, :emit_events

    def discard_contract_alerts
      # Alert rows first, in a stable order, or this deadlocks against evaluation and edits.
      alert_ids = product.contract_alerts.order(:id).lock.pluck(:id)

      UsageMonitoring::ContractAlertThreshold.where(contract_alert_id: alert_ids).delete_all
      deleted_at = Time.current
      UsageMonitoring::ContractAlert.where(id: alert_ids).update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
