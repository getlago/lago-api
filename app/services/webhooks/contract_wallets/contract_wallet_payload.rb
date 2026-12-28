# frozen_string_literal: true

module Webhooks
  module ContractWallets
    module ContractWalletPayload
      include CatalogWalletPayload

      private

      def object_type
        "contract_wallet"
      end
    end
  end
end
