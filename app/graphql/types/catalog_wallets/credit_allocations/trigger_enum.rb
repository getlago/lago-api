# frozen_string_literal: true

module Types
  module CatalogWallets
    module CreditAllocations
      class TriggerEnum < Types::BaseEnum
        graphql_name "WalletCreditAllocationTriggerEnum"

        ::CreditAllocationRule::TRIGGERS.each_value do |trigger|
          value trigger
        end
      end
    end
  end
end
