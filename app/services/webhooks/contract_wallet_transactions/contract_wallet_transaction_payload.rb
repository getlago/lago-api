# frozen_string_literal: true

module Webhooks
  module ContractWalletTransactions
    module ContractWalletTransactionPayload
      private

      def object_serializer
        RenderedBody.new(body: JSON.parse(options.fetch(:payload)))
      end

      def object_type
        "contract_wallet_transaction"
      end
    end
  end
end
