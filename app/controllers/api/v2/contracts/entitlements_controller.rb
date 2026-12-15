# frozen_string_literal: true

module Api
  module V2
    module Contracts
      # Shows the effective entitlement of one feature on a contract, grants or removes a feature, and sets or resets
      # one of its values, in the v2 contract entitlement shape.
      class EntitlementsController < Api::V2::BaseController
        include Api::V2::ContractLookup

        serializable_with ::V2::ContractEntitlementSerializer, root: :contract_entitlement, expand_on: []

        cursor_paginated_index(::Entitlement::Entitlement)
        date_range_filtered_index(:created_at)

        # Before the lookup, like the cursor of the paginated lists.
        before_action :reject_pagination!, except: :index
        before_action :load_contract

        # Pages on the plan or contract row that grants each feature, newest first, then renders the effective
        # entitlement of the features of the page.
        def index
          result = ::Entitlement::ContractEntitlementsQuery.call(
            organization: current_organization,
            pagination: cursor,
            filters: {contract_id: contract.id, **date_range_filters}
          )

          if result.success?
            render_contract_entitlements(result.entitlements) do |entitlements|
              ::Entitlement::SubscriptionEntitlement.for_contract_entitlements(contract, entitlements)
            end
          else
            render_error_response(result)
          end
        end

        # A feature that does not apply to the contract (unknown, never granted or removed) is not found.
        def show
          feature = current_organization.features.find_by(code: params[:code])
          entitlement = feature && ::Entitlement::SubscriptionEntitlement.for_contract_feature(contract, feature)

          if entitlement
            render_contract_entitlement(entitlement)
          else
            not_found_error(resource: "feature")
          end
        end

        # The feature, the privileges, the values and whether the feature already applies are checked by the service
        # under the contract and catalog plan locks. An unknown code of the body is a 404, as the plan grant answers.
        def create
          entitlement = params[:entitlement]
          return missing_parameter_error(ActionController::ParameterMissing.new(:entitlement)) unless entitlement.is_a?(ActionController::Parameters)

          # permit drops a values that is not a list of objects, and a single object would fail on map.
          values = entitlement[:values]
          values_list = values.nil? || (values.is_a?(Array) && values.all?(ActionController::Parameters))
          return validation_errors(errors: {values: ["value_is_invalid"]}) unless values_list

          result = ::Entitlement::ContractEntitlementGrantService.call(
            contract:,
            feature_code: create_params[:feature_code],
            values: create_params[:values].presence&.map(&:to_h)
          )

          if result.success?
            render_contract_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        # Renders the entitlement as it applied before the removal.
        def destroy
          result = ::Entitlement::ContractFeatureRemoveService.call(contract:, feature_code: params[:code])

          if result.success?
            render_contract_entitlement(result.entitlement)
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
            render_contract_entitlement(result.entitlement)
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
            render_contract_entitlement(result.entitlement)
          else
            render_error_response(result)
          end
        end

        private

        attr_reader :contract

        # Not params.expect, which raises on a root holding only a blank values. permit keeps an explicit null value,
        # which the service refuses as value_is_mandatory.
        def create_params
          @create_params ||= params[:entitlement].permit(:feature_code, values: %i[privilege_code value])
        end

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
