# frozen_string_literal: true

module Wallets
  class TerminateService < BaseService
    Result = BaseResult[:wallet]

    def initialize(wallet:)
      @wallet = wallet
      super
    end

    def call
      return result.not_found_failure!(resource: "wallet") unless wallet
      unless wallet.terminated?
        ActiveRecord::Base.transaction do
          wallet.mark_as_terminated!
          wallet.recurring_transaction_rules.find_each do |recurring_transaction_rule|
            Wallets::RecurringTransactionRules::TerminateService.call(recurring_transaction_rule: recurring_transaction_rule)
          end
          wallet.customer.flag_wallets_for_refresh
          expire_pending_top_ups
          SendWebhookJob.perform_after_commit("wallet.terminated", wallet)
        end
      end

      result.wallet = wallet
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :wallet

    # A top-up gated on its payment would otherwise stay payable after the termination, and its
    # payment would settle credits on a wallet that can no longer use, void or refund them.
    # The job closes what can still pay it (WalletTransactions::ExpirePendingService), after the commit
    # since it calls the provider.
    def expire_pending_top_ups
      wallet.wallet_transactions.inbound.pending
        .where(invoice_requires_successful_payment: true)
        .find_each { |wallet_transaction| WalletTransactions::ExpirePendingJob.perform_after_commit(wallet_transaction) }
    end
  end
end
