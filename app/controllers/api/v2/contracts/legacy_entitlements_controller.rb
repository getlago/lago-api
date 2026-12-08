# frozen_string_literal: true

module Api
  module V2
    module Contracts
      # The phase 1 entitlements of a contract (list, update, feature and privilege removal):
      # the v1 request body, the v2 contract entitlement shape and the v2 errors.
      class LegacyEntitlementsController < Api::V2::BaseController
        include Api::EntitlementsErrors
        include Api::V2::ContractEntitlementsScope

        # The list is returned whole.
        def index
          render_entitlements(::Entitlement::SubscriptionEntitlement.for_contract(contract))
        end

        def update
          permitted = params.slice(:entitlements).permit(entitlements: {})
          # An empty map is valid: it changes nothing. A missing or non-map value is a 400.
          return missing_parameter_error(ActionController::ParameterMissing.new(:entitlements)) unless permitted.key?(:entitlements)

          result = ::Entitlement::ContractEntitlementUpdateService.call(
            contract:,
            entitlements_params: permitted[:entitlements].to_h
          )

          if result.success?
            render_entitlements(result.entitlements)
          else
            render_entitlements_error(result)
          end
        end

        # Renders the entitlement as it applied before the removal.
        def destroy
          result = ::Entitlement::ContractFeatureRemoveService.call(contract:, feature_code: params[:code])

          if result.success?
            render_entitlement(result.entitlement)
          else
            render_error_response(result)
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
