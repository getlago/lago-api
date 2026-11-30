# frozen_string_literal: true

module RecurringAggregationSnapshots
  class DeleteTerminatedContractService < BaseService
    Result = BaseResult

    def initialize(contract:)
      @contract = contract

      super
    end

    # Only the contract reads its snapshots: a replacement on the same external id starts from a full
    # scan. Once its billing is finished, nothing reads them, and the pruning of a later write never comes.
    def call
      return result unless contract.billing_finished?

      ContractRecurringAggregationSnapshot.where(organization_id: contract.organization_id, contract_id: contract.id).delete_all

      result
    end

    private

    attr_reader :contract
  end
end
