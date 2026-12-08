# frozen_string_literal: true

module Api
  module V2
    # Shared setup of the v2 contract entitlement controllers: the contract lookup, its 404 and the
    # v2 contract entitlement shape.
    module ContractEntitlementsScope
      extend ActiveSupport::Concern

      included do
        include Api::V2::ContractLookup

        serializable_with ::V2::ContractEntitlementSerializer, root: :entitlement, expand_on: []

        # Before the lookup, like the cursor of the paginated lists.
        before_action :reject_pagination!
        before_action :load_contract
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
