# frozen_string_literal: true

module RecurringAggregationSnapshots
  # A finalized contract invoice can be the last reader of its terminated contracts' snapshots
  class DeleteInvoiceTerminatedContractsService < BaseService
    Result = BaseResult

    def initialize(invoice:)
      @invoice = invoice

      super
    end

    def call
      return result unless invoice.contract?

      contract_rate_card_ids = invoice.billing_operations.where(organization_id: invoice.organization_id).select(:contract_rate_card_id)
      contract_ids = ContractRateCard.with_discarded
        .where(organization_id: invoice.organization_id, id: contract_rate_card_ids)
        .select(:contract_id)

      Contract.terminated.where(organization_id: invoice.organization_id, id: contract_ids).find_each do |contract|
        DeleteTerminatedContractService.call!(contract:)
      end

      result
    end

    private

    attr_reader :invoice
  end
end
