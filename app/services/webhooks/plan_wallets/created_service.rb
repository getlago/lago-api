# frozen_string_literal: true

module Webhooks
  module PlanWallets
    class CreatedService < Webhooks::BaseService
      include PlanWalletPayload

      private

      def webhook_type
        "plan_wallet.created"
      end
    end
  end
end
