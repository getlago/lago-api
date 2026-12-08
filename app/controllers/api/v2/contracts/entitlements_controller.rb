# frozen_string_literal: true

module Api
  module V2
    module Contracts
      # Shows the effective entitlement of one feature on a contract, and sets or resets one of its values, in the v2
      # contract entitlement shape.
      class EntitlementsController < Api::V2::BaseController
        include Api::EntitlementsErrors
        include Api::V2::ContractLookup

        serializable_with ::V2::ContractEntitlementSerializer, root: :entitlement, expand_on: []

        # Before the lookup, like the cursor of the paginated lists.
        before_action :reject_pagination!
        before_action :load_contract

        # The list is returned whole.
        def index
          render_entitlements(::Entitlement::SubscriptionEntitlement.for_contract(contract))
        end

        # A feature that does not apply to the contract (unknown, never granted or removed) is not found.
        def show
          feature = current_organization.features.find_by(code: params[:code])
          entitlement = feature && ::Entitlement::SubscriptionEntitlement.for_contract_feature(contract, feature)

          if entitlement
            render_entitlement(entitlement)
          else
            not_found_error(resource: "feature")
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

        # REST pins the value, even when it equals the plan value; null removes the plan value for the contract.
        def update_value
          return missing_parameter_error(ActionController::ParameterMissing.new(:value)) unless params.key?(:value)

          result = ::Entitlement::ContractEntitlementValueUpdateService.call(
            contract:,
            feature_code: params[:code],
            privilege_code: params[:privilege_code],
            value: params[:value]
          )

          if result.success?
            render_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        # Drops the contract's own value or removal of the privilege, so the plan value applies again.
        def destroy_value
          result = ::Entitlement::ContractEntitlementValueResetService.call(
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

        private

        attr_reader :contract

        def load_contract
          @contract = find_contract(params[:external_id])
          not_found_error(resource: "contract") unless @contract
        end

        def resource_name
          "contract"
        end
      end
    end
  end
end
