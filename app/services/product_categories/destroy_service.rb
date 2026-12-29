# frozen_string_literal: true

module ProductCategories
  class DestroyService < BaseService
    Result = BaseResult[:product_category]

    activity_loggable(
      action: "product_category.deleted",
      record: -> { product_category }
    )

    def initialize(product_category:)
      @product_category = product_category
      super
    end

    def call
      return result.not_found_failure!(resource: "product_category") unless product_category

      ActiveRecord::Base.transaction do
        # Checked once the cards of all its products are locked: until then, one can be attached.
        RateCard.where(product_id: product_category.products.select(:id)).order(:id).lock.pluck(:id)
        if product_category.attached_to_plan_or_subscription?
          return result.single_validation_failure!(field: :product_category, error_code: "attached_to_plan_or_subscription")
        end

        product_category.products.find_each do |product|
          Products::DestroyService.call!(product:, emit_events: false)
        end

        product_category.discard!
        SendWebhookJob.perform_after_commit("product_category.deleted", product_category)
      end

      result.product_category = product_category
      result
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :product_category
  end
end
