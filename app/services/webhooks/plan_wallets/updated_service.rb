# frozen_string_literal: true

module Webhooks
  module PlanWallets
    class UpdatedService < Webhooks::BaseService
      include PlanWalletPayload

      private

      def webhook_type
        "plan_wallet.updated"
      end
    end
  end
end
