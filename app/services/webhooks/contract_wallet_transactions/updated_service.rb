# frozen_string_literal: true

module Webhooks
  module ContractWalletTransactions
    class UpdatedService < Webhooks::BaseService
      include ContractWalletTransactionPayload

      private

      def webhook_type
        "contract_wallet_transaction.updated"
      end
    end
  end
end
