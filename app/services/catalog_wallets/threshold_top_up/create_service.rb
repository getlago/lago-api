# frozen_string_literal: true

module CatalogWallets
  module ThresholdTopUp
    class CreateService < BaseService
      Result = BaseResult[:wallet_transaction]

      BURST_TOP_UPS = 3
      BURST_WINDOW = 10.minutes

      class RefreshPendingError < StandardError; end

      def initialize(wallet:, failed_transaction_id: nil)
        @wallet = wallet
        @failed_transaction_id = failed_transaction_id
        super
      end

      def call
        refresh_changed_balance

        # Same lock order as Contracts::TerminateService and CatalogWallets::Ledger: contract, customer, wallet.
        # requires_new so a failure rolls back this block even inside a caller's transaction.
        contract.with_lock("FOR NO KEY UPDATE", requires_new: true) do
          Customers::LockService.call(customer_id: wallet.customer_id, scope: :catalog_wallet) do
            wallet.lock!("FOR NO KEY UPDATE")
            eligibility = Eligibility.new(wallet:)
            next unless checked?(eligibility)
            raise RefreshPendingError if settled_since_refresh? || draft_changed_since_refresh?
            next unless eligibility.due?

            report_burst if eligibility.credit_allocation.purchase_amount_cents.positive?
            wallet_transaction = create_wallet_transaction(eligibility.credit_allocation)

            if wallet_transaction.purchase_amount_cents.zero?
              CatalogWallets::Ledger::SettleService.call!(wallet_transaction:)
            else
              Invoices::CreateCreditPurchaseService.call!(wallet_transaction:)
            end

            result.wallet_transaction = wallet_transaction.reload
          end
        end

        result
      rescue RefreshPendingError
        # A retry passes only after a newer refresh, and not every invoice write flags the contract for one.
        contract.flag_wallets_for_refresh(only_when_unflagged: true)
        raise
      rescue BaseLockService::FailedToAcquireLock => e
        result.lock_acquisition_failure!(message: e.message, error: e)
      rescue ActiveRecord::RecordNotUnique => e
        if violated_unique_index(e) == "index_catalog_wallet_transactions_one_pending_ongoing_balance"
          result
        else
          raise
        end
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e.result.error)
      end

      private

      attr_reader :wallet, :failed_transaction_id

      def contract
        @contract ||= wallet.contract
      end

      # Usage can drop after the refresh that queued this top-up, so a flagged contract is priced again before the
      # locks. Only once: events flag a busy contract after every refresh, so waiting for no flag would starve it.
      def refresh_changed_balance
        return unless contract.awaiting_wallet_refresh?

        eligibility = Eligibility.new(wallet:)
        return unless checked?(eligibility) && eligibility.due?

        refresh = CatalogWallets::OngoingBalance::RefreshService.call(contract:)
        raise RefreshPendingError if refresh.wallets.empty?
      rescue BaseService::ThrottlingError, *CatalogWallets::RefreshJob::RETRIED_ERRORS
        raise RefreshPendingError
      end

      def checked?(eligibility)
        eligibility.live? && !failed_again? && !wallet.customer.error_details.tax_error.exists?
      end

      def failed_again?
        return false if failed_transaction_id.nil?

        last_failed_id = wallet.transactions.automatic_paid.failed.order(failed_at: :desc, id: :desc).pick(:id)
        last_failed_id != failed_transaction_id
      end

      def settled_since_refresh?
        CatalogWalletTransaction
          .where(
            organization_id: wallet.organization_id,
            catalog_wallet_id: CatalogWallet.where(contract_id: wallet.contract_id).select(:id)
          )
          .inbound
          .settled
          .where(CatalogWalletTransaction.arel_table[:settled_at].gt(wallet.last_ongoing_balance_sync_at))
          .exists?
      end

      def draft_changed_since_refresh?
        cards = ContractRateCard.with_discarded.where(organization_id: wallet.organization_id, contract_id: wallet.contract_id)
        operations = BillingOperation.where(organization_id: wallet.organization_id, contract_rate_card_id: cards.select(:id))
        invoices = Invoice.where(organization_id: wallet.organization_id, id: operations.select(:invoice_id))
        synced_at = wallet.last_ongoing_balance_sync_at

        invoices.where(status: %i[draft deleted]).where(Invoice.arel_table[:updated_at].gt(synced_at))
          .or(invoices.where(Invoice.arel_table[:finalized_at].gt(synced_at)))
          .exists?
      end

      def report_burst
        count = wallet.transactions.automatic_paid.where(created_at: BURST_WINDOW.ago..).count
        return if count < BURST_TOP_UPS

        context = {wallet_id: wallet.id, organization_id: wallet.organization_id, top_ups: count}
        Rails.logger.warn("Automatic contract wallet top-up burst #{context.map { |k, v| "#{k}=#{v}" }.join(" ")}")
        Sentry.capture_message("Automatic contract wallet top-up burst", level: :warning, extra: context)
      end

      def create_wallet_transaction(credit_allocation)
        wallet.transactions.create!(
          organization_id: wallet.organization_id,
          direction: :inbound,
          status: :pending,
          reason: :credit_allocation,
          allocation_type: :ongoing_balance,
          credit_allocation:,
          credit_amount_cents: credit_allocation.credit_amount_cents,
          purchase_amount_cents: credit_allocation.purchase_amount_cents,
          priority: credit_allocation.priority,
          invoice_requires_successful_payment:
            credit_allocation.purchase_amount_cents.zero? ? nil : credit_allocation.invoice_requires_successful_payment,
          remaining_credit_amount_cents: 0
        )
      end
    end
  end
end
