# frozen_string_literal: true

module Invoices
  class FlagContractWalletsForRefreshService < BaseService
    Result = BaseResult

    def initialize(invoice:)
      @invoice = invoice

      super
    end

    def call
      return result unless invoice.organization.catalog_wallets_enabled?

      # After commit, so the contract rows stay out of the lock order of the transaction holding this invoice,
      # and the billing run has linked its operations to it.
      after_commit { billed_contracts.each(&:flag_wallets_for_refresh) }

      result
    end

    private

    attr_reader :invoice

    # A refresh can leave a contract without a fee on its draft, while its billing operation stays linked.
    def billed_contracts
      card_ids = invoice.billing_operations.select(:contract_rate_card_id)
      operation_contract_ids = ContractRateCard.with_discarded.where(id: card_ids).distinct.pluck(:contract_id)
      contract_ids = invoice.contract_fees.distinct.pluck(:contract_id) | operation_contract_ids

      invoice.organization.contracts.where(id: contract_ids).order(:id)
    end
  end
end
