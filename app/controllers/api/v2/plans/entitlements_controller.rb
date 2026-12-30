# frozen_string_literal: true

module Api
  module V2
    module Plans
      # Lists, shows, grants and removes the entitlements of a catalog plan, and sets or removes one of their
      # privilege values, with the v2 body, response and errors.
      class EntitlementsController < Api::V2::BaseController
        serializable_with ::V2::PlanEntitlementSerializer, root: :plan_entitlement, expand_on: []

        cursor_paginated_index(::Entitlement::Entitlement)

        # Before the lookup, like the cursor of the paginated lists.
        before_action :reject_pagination!, except: :index
        before_action :find_catalog_plan

        def index
          result = ::Entitlement::PlanEntitlementsQuery.call(
            organization: current_organization,
            pagination: cursor,
            filters: {catalog_plan_id: catalog_plan.id}
          )

          if result.success?
            # The serializer reads the plan code, which the GraphQL list does not, so only this endpoint preloads it.
            ActiveRecord::Associations::Preloader.new(records: result.entitlements.records, associations: :catalog_plan).call
            render_plan_entitlements(result.entitlements)
          else
            render_error_response(result)
          end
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

          # permit drops a values that is not a list of objects, and a single object would fail on map.
          values = entitlement[:values]
          values_list = values.nil? || (values.is_a?(Array) && values.all?(ActionController::Parameters))
          return validation_errors(errors: {values: ["value_is_invalid"]}) unless values_list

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
