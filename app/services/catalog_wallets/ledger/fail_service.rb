# frozen_string_literal: true

module CatalogWallets
  module Ledger
    class FailService < BaseService
      Result = BaseResult[:wallet_transaction]

      def initialize(wallet_transaction:)
        @wallet_transaction = wallet_transaction
        super
      end

      def call
        with_ledger_lock(wallet) do
          wallet_transaction.lock!("FOR NO KEY UPDATE")
          next unless wallet_transaction.pending?

          wallet_transaction.update!(status: :failed, failed_at: Time.current)
          enqueue_threshold_top_up
        end

        result.wallet_transaction = wallet_transaction
        result
      end

      private

      attr_reader :wallet_transaction

      def wallet
        @wallet ||= wallet_transaction.catalog_wallet
      end

      def enqueue_threshold_top_up
        return unless CatalogWallets::ThresholdTopUp::Eligibility.new(wallet:).credit_allocation

        if wallet_transaction.automatic_paid?
          return if previous_automatic_paid_failed?

          run_at = wallet_transaction.failed_at + CatalogWallets::ThresholdTopUp::Eligibility::PAUSE_AFTER_FAILURE
          enqueue_after_commit(CatalogWallets::ThresholdTopUp::CreateJob.set(wait_until: run_at), wallet.id, wallet_transaction.id)
        elsif wallet_transaction.top_up?
          enqueue_after_commit(CatalogWallets::ThresholdTopUp::CreateJob, wallet.id)
        end
      end

      # Only the first failure in a row schedules a recheck: the next ones wait for a balance change, as v1 does,
      # so a card that keeps declining is not charged every hour.
      def previous_automatic_paid_failed?
        wallet.transactions.automatic_paid
          .where(created_at: ...wallet_transaction.created_at)
          .order(created_at: :desc, id: :desc)
          .first&.failed?
      end

      # An after_commit block, not perform_after_commit: perform_after_commit cannot take `set` (see ApplicationJob).
      def enqueue_after_commit(job, *arguments)
        after_commit { job.perform_later(*arguments) if wallet.organization.catalog_wallets_enabled? }
      end
    end
  end
end
