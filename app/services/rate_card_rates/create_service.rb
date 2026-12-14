# frozen_string_literal: true

module RateCardRates
  class CreateService < BaseService
    Result = BaseResult[:rate_card_rate]

    # Default date of the first rate of a card that bills no one, and the lower bound of every rate.
    MINIMUM_EFFECTIVE_FROM = Time.utc(1970, 1, 1).freeze

    def initialize(rate_card:, params:, emit_events: true)
      @rate_card = rate_card
      @params = params.to_h.with_indifferent_access
      @emit_events = emit_events
      super
    end

    activity_loggable(
      action: "rate_card_rate.created",
      record: -> { result.rate_card_rate },
      condition: -> { emit_events }
    )

    def call
      return result.not_found_failure!(resource: "rate_card") unless rate_card

      parsed_effective_from = Utils::Datetime.parse_any(params[:effective_from])
      if parsed_effective_from && parsed_effective_from < MINIMUM_EFFECTIVE_FROM
        return result.single_validation_failure!(field: :effective_from, error_code: "must_not_be_before_minimum_date")
      end

      normalized = ::RateProperties::NormalizeRangesService.call(rate_properties: params[:rate_properties])
      return result.fail_with_error!(normalized.error) if normalized.failure?

      ActiveRecord::Base.transaction do
        # Serializes concurrent creates so only one of them can be the first rate of the card.
        rate_card.lock!
        effective_from = resolve_effective_from

        rate = rate_card.rates.create!(
          organization_id: rate_card.organization_id,
          code: params[:code].presence,
          effective_from:,
          rate_model: params[:rate_model],
          rate_properties: normalized.rate_properties,
          min_amount_cents: params[:min_amount_cents] || 0,
          billing_interval_count: params[:billing_interval_count] || 1,
          billing_interval_unit: params[:billing_interval_unit],
          applied_pricing_unit_conversion_rate: params[:applied_pricing_unit_conversion_rate]
        )

        result.rate_card_rate = rate
        RateCardRates::ApplyRateChangeJob.perform_after_commit(rate.id)
        if emit_events
          SendWebhookJob.perform_after_commit("rate_card_rate.created", rate)
        end
      end
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(
        e,
        "index_rate_card_rates_on_rate_card_id_and_code" => :code,
        "index_rate_card_rates_on_rate_card_id_and_effective_from" => :effective_from
      )
    end

    private

    attr_reader :rate_card, :params, :emit_events

    # The first rate of a card that bills no one may start in the past, or default to the minimum date:
    # no billed period depends on it. Any other rate starts today at the earliest.
    def resolve_effective_from
      effective_from = params[:effective_from]
      return effective_from.presence || MINIMUM_EFFECTIVE_FROM if first_rate_of_unbilled_card?

      if Utils::Datetime.before_today?(effective_from, timezone: rate_card.organization.timezone)
        result.single_validation_failure!(field: :effective_from, error_code: "must_not_be_before_today").raise_if_error!
      end

      effective_from
    end

    def first_rate_of_unbilled_card?
      !rate_card.rates.exists? && !rate_card.attached_to_subscriptions?
    end
  end
end
