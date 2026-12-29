# frozen_string_literal: true

module Queries
  class ContractWalletConsumptionsQueryFiltersContract < Dry::Validation::Contract
    params do
      optional(:wallet_transaction_id).maybe(:string, format?: Regex::UUID)
      optional(:invoice_id).maybe(:string, format?: Regex::UUID)
    end
  end
end
