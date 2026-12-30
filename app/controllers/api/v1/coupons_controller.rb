# frozen_string_literal: true

module Api
  module V1
    class CouponsController < Api::V1::BaseController
      def create
        result = Coupons::CreateService.call(
          input_params.merge(organization_id: current_organization.id)
        )

        if result.success?
          render_coupon(result.coupon)
        else
          render_error_response(result)
        end
      end

      def update
        coupon = current_organization.coupons.find_by(code: params[:code])

        result = Coupons::UpdateService.call(
          coupon:,
          params: input_params
        )

        if result.success?
          render_coupon(result.coupon)
        else
          render_error_response(result)
        end
      end

      def destroy
        coupon = current_organization.coupons.find_by(code: params[:code])
        result = Coupons::DestroyService.call(coupon:)

        if result.success?
          render_coupon(result.coupon)
        else
          render_error_response(result)
        end
      end

      def show
        coupon = current_organization.coupons.find_by(
          code: params[:code]
        )

        return not_found_error(resource: "coupon") unless coupon

        render_coupon(coupon)
      end

      def index
        result = CouponsQuery.call(
          organization: current_organization,
          pagination: {
            page: page_number,
            limit: page_size
          }
        )

        if result.success?
          render(
            json: ::CollectionSerializer.new(
              result.coupons,
              ::V1::CouponSerializer,
              collection_name: "coupons",
              meta: pagination_metadata(result.coupons)
            )
          )
        else
          render_error_response(result)
        end
      end

      private

      def input_params
        permitted = params.require(:coupon).permit(
          :name,
          :code,
          :description,
          :coupon_type,
          :amount_cents,
          :amount_currency,
          :percentage_rate,
          :frequency,
          :frequency_duration,
          :expiration,
          :expiration_at,
          :reusable,
          applies_to: [
            plan_codes: [],
            billable_metric_codes: [],
            fee_types: []
          ]
        ).to_h

        # Strong params silently drop a null or non-list fee_types, which must
        # reach the validation instead of passing as "no limitation".
        raw_applies_to = params.require(:coupon)[:applies_to]
        if raw_applies_to.is_a?(ActionController::Parameters) && raw_applies_to.key?(:fee_types)
          permitted[:applies_to] = (permitted[:applies_to] || {})
            .merge(fee_types: raw_fee_types(raw_applies_to[:fee_types]))
        end

        permitted
      end

      def raw_fee_types(value)
        value.is_a?(ActionController::Parameters) ? value.to_unsafe_h : value
      end

      def render_coupon(coupon)
        render(
          json: ::V1::CouponSerializer.new(
            coupon,
            root_name: "coupon"
          )
        )
      end

      def resource_name
        "coupon"
      end
    end
  end
end
