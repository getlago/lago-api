# frozen_string_literal: true

module Webhooks
  module PlanWallets
    class DeletedService < Webhooks::BaseService
      include PlanWalletPayload

      private

      def webhook_type
        "plan_wallet.deleted"
      end
    end
  end
end
