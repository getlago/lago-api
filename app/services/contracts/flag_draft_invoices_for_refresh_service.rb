# frozen_string_literal: true

module Contracts
  # Flags the draft invoices that carry the contract's fees so Clock::RefreshDraftInvoicesJob refreshes them.
  # Runs in Contracts::FlagDraftInvoicesForRefreshJob, after the change commits: a refresh locks the invoice
  # row before its fees reference the contract, so flagging under the contract lock could deadlock with it.
  class FlagDraftInvoicesForRefreshService < BaseService
    Result = BaseResult

    BATCH_SIZE = 1_000

    def initialize(contract:)
      @contract = contract
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      # Read once, without locks, among the drafts of the contract's customer.
      draft_ids = Invoice.draft
        .where(organization_id: contract.organization_id, customer_id: contract.customer_id)
        .where(id: Fee.where(contract_id: contract.id).select(:invoice_id))
        .pluck(:id)

      # One statement per batch, outside any transaction: row locks are held for one batch only.
      # Drafts already flagged are not skipped: a refresh in progress has cleared the flag in its
      # uncommitted transaction, so only an UPDATE that waits on its row lock flags it again.
      draft_ids.each_slice(BATCH_SIZE) do |ids|
        Invoice.draft.where(id: ids) # rubocop:disable Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change
          .update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations
      end

      result
    end

    private

    attr_reader :contract
  end
end
