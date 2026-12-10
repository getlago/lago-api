# frozen_string_literal: true

module Api
  module V2
    module Contracts
      # The entitlements of a contract: the v1 request body, the v2 contract entitlement shape and the v2 errors.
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
