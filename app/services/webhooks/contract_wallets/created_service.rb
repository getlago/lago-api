# frozen_string_literal: true

module Webhooks
  module ContractWallets
    class CreatedService < Webhooks::BaseService
      include ContractWalletPayload

      private

      def webhook_type
        "contract_wallet.created"
      end
    end
  end
end
