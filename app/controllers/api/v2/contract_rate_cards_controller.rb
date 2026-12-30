# frozen_string_literal: true

module Api
  module V2
    class ContractRateCardsController < Api::V2::BaseController
      include Api::RatePricingGroupKeys
      include Api::V2::ContractLookup

      cursor_paginated_index(ContractRateCard)
      date_range_filtered_index(:created_at)
      serializable_with ::V2::ContractAppliedRateCardSerializer, root: :applied_rate_card

      rejects_rate_pricing_group_keys :applied_rate_card, :rate_phases, :rate_override, only: :create

      def create
        contract = find_contract(params[:contract_external_id])
        return not_found_error(resource: "contract") unless contract

        result = ::ContractRateCards::CreateService.call(
          contract:,
          params: create_params.to_h.deep_symbolize_keys
        )

        if result.success?
          render_applied_rate_card(result.contract_rate_card)
        else
          render_error_response(result)
        end
      end

      def show
        contract_rate_card = find_contract_rate_card

        return not_found_error(resource: "applied_rate_card") unless contract_rate_card

        render_applied_rate_card(contract_rate_card)
      end

      def update
        contract_rate_card = find_contract_rate_card
        result = ::ContractRateCards::UpdateService.call(
          contract_rate_card:,
          params: update_params.to_h.deep_symbolize_keys
        )

        if result.success?
          render_applied_rate_card(result.contract_rate_card)
        else
          render_error_response(result)
        end
      end

      def destroy
        contract_rate_card = find_contract_rate_card
        result = ::ContractRateCards::DestroyService.call(contract_rate_card:)

        if result.success?
          render_applied_rate_card(result.contract_rate_card)
        else
          render_error_response(result)
        end
      end

      def index
        contract = find_contract(params[:contract_external_id])
        return not_found_error(resource: "contract") unless contract

        result = ::ContractRateCardsQuery.call(
          organization: current_organization,
          pagination: cursor,
          filters: {contract_id: contract.id, **date_range_filters}
        )

        if result.success?
          render_applied_rate_cards(result.contract_rate_cards.includes(:contract, rate_card: [:product, :product_filter]))
        else
          render_error_response(result)
        end
      end

      private

      def find_contract_rate_card
        contract = find_contract(params[:contract_external_id])
        contract&.applied_rate_cards&.joins(:rate_card)&.find_by(rate_cards: {code: params[:code]})
      end

      def create_params
        params.require(:applied_rate_card).permit(
          :rate_card_code, :units, :billing_anchor_date, :billing_scope, :start_date,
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
        params.require(:applied_rate_card).permit(:units, :billing_anchor_date, :billing_scope, :apply_units)
      end

      def resource_name
        "contract_rate_card"
      end
    end
  end
end
