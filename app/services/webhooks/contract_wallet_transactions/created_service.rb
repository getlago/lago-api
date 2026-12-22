# frozen_string_literal: true

module Webhooks
  module ContractWalletTransactions
    class CreatedService < Webhooks::BaseService
      include ContractWalletTransactionPayload

      private

      def webhook_type
        "contract_wallet_transaction.created"
      end
    end
  end
end
