# frozen_string_literal: true

module Api
  module V2
    module Plans
      # Sets one privilege value of a feature already granted to a catalog plan, with the v2 body, response and errors.
      class EntitlementsController < Api::V2::BaseController
        serializable_with ::V2::PlanEntitlementSerializer, root: :plan_entitlement, expand_on: []

        # Before the lookup, like the cursor of the paginated lists.
        before_action :reject_pagination!
        before_action :find_catalog_plan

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

        private

        attr_reader :catalog_plan

        # A legacy plan is not a catalog plan: it is not found here.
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
