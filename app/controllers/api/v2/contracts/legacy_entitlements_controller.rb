# frozen_string_literal: true

module Api
  module V2
    module Contracts
      # The phase 1 writes of the contract entitlements (update with the v1 request body, privilege removal).
      # It reuses the contract lookup and the v2 shape of EntitlementsController; only these actions are routed here.
      class LegacyEntitlementsController < EntitlementsController
        def update
          permitted = params.slice(:entitlements).permit(entitlements: {})
          # An empty map is valid: it changes nothing. A missing or non-map value is a 400.
          return missing_parameter_error(ActionController::ParameterMissing.new(:entitlements)) unless permitted.key?(:entitlements)

          result = ::Entitlement::ContractEntitlementUpdateService.call(
            contract:,
            entitlements_params: permitted[:entitlements].to_h,
            # REST contract writes keep a value equal to the plan value; GraphQL keeps the dropped rule.
            pinned: true
          )

          if result.success?
            render_entitlements(result.entitlements)
          else
            render_entitlements_error(result)
          end
        end

        # Renders the entitlement after the removal of the value.
        def destroy_privilege
          result = ::Entitlement::ContractFeaturePrivilegeRemoveService.call(
            contract:,
            feature_code: params[:code],
            privilege_code: params[:privilege_code]
          )

          if result.success?
            render_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end
      end
    end
  end
end
