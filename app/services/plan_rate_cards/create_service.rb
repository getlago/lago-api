# frozen_string_literal: true

module PlanRateCards
  class CreateService < BaseService
    Result = BaseResult[:plan_rate_card]

    activity_loggable(
      action: "plan_rate_card.created",
      record: -> { result.plan_rate_card }
    )

    def initialize(catalog_plan:, params:)
      @catalog_plan = catalog_plan
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "plan") unless catalog_plan

      # The plan is checked once locked: until then, a contract can start following it, its currency can
      # change or it can be deleted.
      catalog_plan.with_lock do
        return result.not_found_failure!(resource: "plan") if catalog_plan.discarded?

        # A plan that contracts follow is immutable: pricing changes go through a new
        # plan and a contract migration.
        if catalog_plan.synced_to_contracts?
          return result.single_validation_failure!(field: :plan, error_code: "plan_locked")
        end

        # Locked too: until it is attached, its currency can change and it can be deleted.
        rate_card = organization.rate_cards.lock("FOR SHARE").find_by(code: params[:rate_card_code])
        return result.not_found_failure!(resource: "rate_card") unless rate_card

        # Fees are billed in the card currency and the invoice in the plan
        # currency; a mismatch must fail at configuration time, not on the
        # first invoice.
        if rate_card.currency != catalog_plan.currency
          return result.single_validation_failure!(field: :currency, error_code: "currency_does_not_match")
        end

        # One card per pricing slice: a plan may hold several cards of the same
        # item only when they cover different filter slices (default + EU, ...).
        if slice_already_priced?(rate_card)
          return result.single_validation_failure!(field: :rate_card, error_code: slice_error_code(rate_card))
        end

        plan_rate_card = catalog_plan.applied_rate_cards.create!(
          organization:,
          rate_card:,
          units: params[:units],
          **params.slice(:billing_scope).compact
        )

        # Phases can be authored atomically with the entry: a provided sequence
        # goes through the same validations as the single-phase ops (an explicit
        # empty list is rejected there) and a failure rolls the whole create
        # back. Omitted or null, the entry starts on a single default terminal
        # phase.
        if params.key?(:rate_phases) && !params[:rate_phases].nil?
          RatePhases::ReplaceService.call!(plan_rate_card:, phases_params: params[:rate_phases], emit_events: false)
        else
          RatePhases::CreateService.call!(plan_rate_card:, params: {code: "default", position: 1}, emit_events: false)
        end

        result.plan_rate_card = plan_rate_card
        plan_rate_card.association(:rate_phases).reset
        SendWebhookJob.perform_after_commit("plan_rate_card.created", plan_rate_card)
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :catalog_plan, :params

    def slice_error_code(rate_card)
      if rate_card.product_filter_id
        "product_filter_already_priced"
      else
        "product_already_priced"
      end
    end

    def slice_already_priced?(rate_card)
      catalog_plan.applied_rate_cards.for_slice(rate_card.product_id, rate_card.product_filter_id).exists?
    end

    def organization
      catalog_plan.organization
    end
  end
end
