# frozen_string_literal: true

module Api
  module V2
    class PlanRateCardsController < Api::V2::BaseController
      include Api::RatePricingGroupKeys

      cursor_paginated_index(PlanRateCard)
      date_range_filtered_index(:created_at)
      serializable_with ::V2::PlanRateCardSerializer, root: :applied_rate_card

      rejects_rate_pricing_group_keys :applied_rate_card, :rate_phases, :rate_override, only: :create

      def create
        result = ::PlanRateCards::CreateService.call(
          catalog_plan: find_catalog_plan,
          params: create_params.to_h.deep_symbolize_keys
        )

        if result.success?
          render_applied_rate_card(result.plan_rate_card)
        else
          render_error_response(result)
        end
      end

      def show
        plan_rate_card = find_plan_rate_card

        return not_found_error(resource: "applied_rate_card") unless plan_rate_card

        render_applied_rate_card(plan_rate_card)
      end

      def update
        plan_rate_card = find_plan_rate_card
        result = ::PlanRateCards::UpdateService.call(
          plan_rate_card:,
          params: update_params.to_h.deep_symbolize_keys
        )

        if result.success?
          render_applied_rate_card(result.plan_rate_card)
        else
          render_error_response(result)
        end
      end

      def destroy
        plan_rate_card = find_plan_rate_card
        result = ::PlanRateCards::DestroyService.call(plan_rate_card:)

        if result.success?
          render_applied_rate_card(result.plan_rate_card)
        else
          render_error_response(result)
        end
      end

      def index
        return not_found_error(resource: "plan") unless find_catalog_plan

        result = ::PlanRateCardsQuery.call(
          organization: current_organization,
          pagination: cursor,
          filters: {plan_id: find_catalog_plan.id, **date_range_filters}
        )

        if result.success?
          render_applied_rate_cards(result.plan_rate_cards.includes(:catalog_plan, rate_card: [:product, :product_filter]))
        else
          render_error_response(result)
        end
      end

      private

      def find_catalog_plan
        return @find_catalog_plan if defined?(@find_catalog_plan)

        @find_catalog_plan = current_organization.catalog_plans.find_by(code: params[:plan_code])
      end

      def find_plan_rate_card
        catalog_plan = find_catalog_plan
        return nil unless catalog_plan

        catalog_plan.applied_rate_cards.joins(:rate_card).find_by(rate_cards: {code: params[:code]})
      end

      def create_params
        params.require(:applied_rate_card).permit(
          :rate_card_code, :units, :billing_scope,
          rate_phases: [
            :code,
            :position,
            :name,
            :billing_interval_cycle_count,
            {rate_override: [
              :rate_model,
              :min_amount_cents,
              :billing_interval_count,
              :billing_interval_unit,
              :pricing_unit_conversion_rate,
              # Structural card fields pass through so the override service can
              # reject them explicitly instead of strong params dropping them.
              :billing_timing,
              :currency,
              :proration,
              :display_on_invoice,
              :regroup_paid_fees,
              :applied_pricing_unit_code,
              {rate_properties: {}}
            ]}
          ]
        )
      end

      def update_params
        params.require(:applied_rate_card).permit(:units, :billing_scope)
      end

      def resource_name
        "plan_rate_card"
      end
    end
  end
end
