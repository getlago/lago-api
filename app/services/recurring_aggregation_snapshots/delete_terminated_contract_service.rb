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
      ActiveRecord::Base.transaction do
        # Two drafts of the contract finalized at once would each see the other still open. The lock
        # waits for the first, and does not conflict with the key-share lock that billing output takes.
        locked_contract = Contract.lock("FOR NO KEY UPDATE").find_by!(organization_id: contract.organization_id, id: contract.id)
        next unless locked_contract.billing_finished?

        ContractRecurringAggregationSnapshot.where(organization_id: contract.organization_id, contract_id: contract.id).delete_all
      end

      result
    end

    private

    attr_reader :contract
  end
end
