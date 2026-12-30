# frozen_string_literal: true

module Webhooks
  module PlanWallets
    module PlanWalletPayload
      include CatalogWalletPayload

      private

      def object_type
        "plan_wallet"
      end
    end
  end
end
