# frozen_string_literal: true

module Webhooks
  module ContractWallets
    class UpdatedService < Webhooks::BaseService
      include ContractWalletPayload

      private

      def webhook_type
        "contract_wallet.updated"
      end
    end
  end
end
