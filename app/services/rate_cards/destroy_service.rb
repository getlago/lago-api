# frozen_string_literal: true

module RateCards
  class DestroyService < BaseService
    Result = BaseResult[:rate_card]

    activity_loggable(
      action: "rate_card.deleted",
      record: -> { result.rate_card }
    )

    def initialize(rate_card:)
      @rate_card = rate_card
      super
    end

    def call
      return result.not_found_failure!(resource: "rate_card") unless rate_card

      # Checked once locked: until then, the card can be attached or deleted.
      rate_card.with_lock do
        return result.not_found_failure!(resource: "rate_card") if rate_card.discarded?

        if rate_card.attached_to_plan_or_subscription?
          return result.single_validation_failure!(field: :rate_card, error_code: "attached_to_plan_or_subscription")
        end

        rate_card.rates.discard_all!
        rate_card.discard!
        SendWebhookJob.perform_after_commit("rate_card.deleted", rate_card)
      end

      result.rate_card = rate_card
      result
    end

    private

    attr_reader :rate_card
  end
end
