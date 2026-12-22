# frozen_string_literal: true

module Contracts
  # Flags the draft invoices that carry the contract's fees so Clock::RefreshDraftInvoicesJob refreshes them.
  # Runs in Contracts::FlagDraftInvoicesForRefreshJob, after the change commits: a refresh locks the invoice
  # row before its fees reference the contract, so flagging under the contract lock could deadlock with it.
  class FlagDraftInvoicesForRefreshService < BaseService
    Result = BaseResult

    def initialize(contract:)
      @contract = contract
      super
    end

    def call
      # Drafts already flagged are not skipped: a refresh in progress has cleared the flag in its
      # uncommitted transaction, so only an UPDATE that waits on its row lock flags it again.
      Invoice.draft # rubocop:disable Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change
        .where(organization_id: contract.organization_id, customer_id: contract.customer_id)
        .where(id: Fee.where(contract_id: contract.id).select(:invoice_id))
        .update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations

      result
    end

    private

    attr_reader :contract
  end
end
