# frozen_string_literal: true

module Webhooks
  module ContractWalletTransactions
    class PaymentFailureService < Webhooks::BaseService
      include ContractWalletTransactionPayload

      private

      def webhook_type
        "contract_wallet_transaction.payment_failure"
      end
    end
  end
end
