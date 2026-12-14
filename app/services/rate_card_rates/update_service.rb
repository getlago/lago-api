# frozen_string_literal: true

module RateCardRates
  class UpdateService < BaseService
    Result = BaseResult[:rate_card_rate]

    activity_loggable(
      action: "rate_card_rate.updated",
      record: -> { rate_card_rate }
    )

    # Terminated rates are frozen, active rates only accept new pricing values,
    # pending rates are fully editable. Frozen fields are rejected on presence:
    # sending one on an active rate is an error even with an unchanged value.
    FROZEN_ON_ACTIVE = %i[effective_from rate_model min_amount_cents billing_interval_count billing_interval_unit].freeze

    # Persisted changes that do not revise billing: replanning on them would record a duplicate snapshot.
    BILLING_IRRELEVANT_ATTRIBUTES = %w[code updated_at].freeze

    def initialize(rate_card_rate:, params:)
      @rate_card_rate = rate_card_rate
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "rate_card_rate") unless rate_card_rate

      # On a card billed by subscriptions only pending rates stay editable:
      # the active rate prices live subscriptions, changes go through appends.
      if rate_card_rate.rate_card.attached_to_subscriptions? && !rate_card_rate.pending?
        return result.single_validation_failure!(field: :rate_card, error_code: "attached_to_subscriptions")
      end

      if rate_card_rate.terminated?
        return result.single_validation_failure!(field: :status, error_code: "terminated_rate_not_editable")
      end

      if rate_card_rate.active?
        frozen_field = FROZEN_ON_ACTIVE.find { params.key?(it) }
        if frozen_field
          return result.single_validation_failure!(field: frozen_field, error_code: "not_editable_on_active_rate")
        end
      end

      # Code is identity: editable until the card is in a plan or subscription.
      if params.key?(:code) && params[:code]&.strip != rate_card_rate.code && rate_card_rate.rate_card.attached_to_plan_or_subscription?
        return result.single_validation_failure!(field: :code, error_code: "attached_to_plan_or_subscription")
      end

      if params.key?(:effective_from) &&
          Utils::Datetime.before_today?(params[:effective_from], timezone: rate_card_rate.organization.timezone)
        return result.single_validation_failure!(field: :effective_from, error_code: "must_not_be_before_today")
      end

      if params.key?(:rate_properties)
        normalized = ::RateProperties::NormalizeRangesService.call(rate_properties: params[:rate_properties])
        return result.fail_with_error!(normalized.error) if normalized.failure?

        params[:rate_properties] = normalized.rate_properties
      end

      ActiveRecord::Base.transaction do
        assign_attributes
        rate_card_rate.save!

        # Code edits and no-op saves are not billing revisions.
        if (rate_card_rate.saved_changes.keys - BILLING_IRRELEVANT_ATTRIBUTES).any?
          RateCardRates::ApplyRateChangeJob.perform_after_commit(rate_card_rate.id)
        end
        SendWebhookJob.perform_after_commit("rate_card_rate.updated", rate_card_rate)
      end

      result.rate_card_rate = rate_card_rate
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(
        e,
        "index_rate_card_rates_on_rate_card_id_and_code" => :code,
        "index_rate_card_rates_on_rate_card_id_and_effective_from" => :effective_from
      )
    end

    private

    attr_reader :rate_card_rate, :params

    def assign_attributes
      rate_card_rate.code = params[:code]&.strip if params.key?(:code)
      rate_card_rate.effective_from = params[:effective_from] if params.key?(:effective_from)
      rate_card_rate.rate_model = params[:rate_model] if params.key?(:rate_model)
      rate_card_rate.rate_properties = params[:rate_properties] if params.key?(:rate_properties)
      rate_card_rate.min_amount_cents = params[:min_amount_cents] if params.key?(:min_amount_cents)
      rate_card_rate.billing_interval_count = params[:billing_interval_count] if params.key?(:billing_interval_count)
      rate_card_rate.billing_interval_unit = params[:billing_interval_unit] if params.key?(:billing_interval_unit)

      if params.key?(:applied_pricing_unit_conversion_rate)
        rate_card_rate.applied_pricing_unit_conversion_rate = params[:applied_pricing_unit_conversion_rate]
      end
    end
  end
end
