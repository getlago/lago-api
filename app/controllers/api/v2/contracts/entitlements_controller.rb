# frozen_string_literal: true

module Api
  module V2
    module Contracts
      # Shows the effective entitlement of one feature on a contract, in the v2 contract entitlement shape.
      class EntitlementsController < Api::V2::BaseController
        include Api::V2::ContractEntitlementsScope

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
      end
    end
  end
end
