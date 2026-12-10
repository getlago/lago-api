# frozen_string_literal: true

module Api
  module V2
    module Plans
      # Lists, shows, grants and removes the entitlements of a catalog plan, and sets or removes one of their
      # privilege values, with the v2 body, response and errors.
      class EntitlementsController < Api::V2::BaseController
        include Api::ListShapeErrors

        serializable_with ::V2::PlanEntitlementSerializer, root: :plan_entitlement, expand_on: []

        # Before the lookup, like the cursor of the paginated lists.
        before_action :reject_pagination!
        before_action :find_catalog_plan

        # Bounded by the entitlement limit of a catalog plan: returned whole, without pagination.
        # The join drops the entitlements of a discarded feature, as v1 does.
        def index
          render_plan_entitlements(catalog_plan.entitlements.joins(:feature).includes(:catalog_plan, :feature, values: :privilege).newest_first)
        end

        def show
          entitlement = find_entitlement

          if entitlement
            render_plan_entitlement(entitlement)
          else
            not_found_error(resource: "feature")
          end
        end

        # Renders the removed entitlement with the values it had, which stay loaded after the discard, and its deleted_at.
        def destroy
          entitlement = find_entitlement
          return not_found_error(resource: "feature") unless entitlement

          result = ::Entitlement::PlanEntitlementDestroyService.call(entitlement:)

          if result.success?
            render_plan_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        # The feature, the privileges and the values are checked by the service under the plan lock.
        def create
          entitlement = params[:entitlement]
          return missing_parameter_error(ActionController::ParameterMissing.new(:entitlement)) unless entitlement.is_a?(ActionController::Parameters)

          raw_values = raw_json_value(:entitlement, :values) { entitlement[:values] }
          shape_errors = list_shape_errors(raw_values, field: :values, item_keys: %i[privilege_code value])
          return validation_errors(errors: shape_errors) if shape_errors

          # permit drops a list or object feature_code, which would then read as missing.
          if entitlement[:feature_code].is_a?(Array) || entitlement[:feature_code].is_a?(ActionController::Parameters)
            return validation_errors(errors: {feature_code: ["value_is_invalid"]})
          end

          result = ::Entitlement::PlanEntitlementGrantService.call(
            plan: catalog_plan,
            feature_code: create_params[:feature_code],
            values: create_params[:values].presence&.map(&:to_h)
          )

          if result.success?
            render_plan_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        # The feature, the privilege and the value are checked by the service under the plan lock.
        # `key?` keeps an explicit null, which the service refuses as value_is_mandatory.
        def update_value
          return missing_parameter_error(ActionController::ParameterMissing.new(:value)) unless params.key?(:value)

          result = ::Entitlement::PlanEntitlementValueUpdateService.call(
            plan: catalog_plan,
            feature_code: params[:feature_code],
            privilege_code: params[:privilege_code],
            value: params[:value]
          )

          if result.success?
            render_plan_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        def destroy_value
          entitlement = find_entitlement(params[:feature_code])
          return not_found_error(resource: "feature") unless entitlement

          result = ::Entitlement::PlanEntitlementPrivilegeDestroyService.call(
            entitlement:,
            privilege_code: params[:privilege_code],
            missing_value_resource: "entitlement_value"
          )

          if result.success?
            render_plan_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        private

        attr_reader :catalog_plan

        # Not params.expect, which raises on a root holding only a blank values. permit keeps an explicit null value,
        # which the service refuses as value_is_mandatory.
        def create_params
          @create_params ||= params[:entitlement].permit(:feature_code, values: %i[privilege_code value])
        end

        # A partial unique index allows one kept entitlement per feature and catalog plan. The join leaves out a
        # discarded feature.
        def find_entitlement(feature_code = params[:code])
          catalog_plan.entitlements
            .for_feature_code(feature_code)
            .preload(:catalog_plan, :feature, values: :privilege)
            .first
        end

        def find_catalog_plan
          @catalog_plan = current_organization.catalog_plans.find_by(code: params[:plan_code])
          not_found_error(resource: "plan") unless @catalog_plan
        end

        def resource_name
          "plan"
        end
      end
    end
  end
end
