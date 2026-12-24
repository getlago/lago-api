# frozen_string_literal: true

module Webhooks
  module ContractWalletTransactions
    module ContractWalletTransactionPayload
      include CatalogWalletPayload

      private

      def object_type
        "contract_wallet_transaction"
      end
    end
  end
end
