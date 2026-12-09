# frozen_string_literal: true

module CatalogWallets
  module ThresholdTopUp
    class Eligibility
      delegate :contract, to: :wallet

      def initialize(wallet:)
        @wallet = wallet
      end

      def credit_allocation
        return @credit_allocation if defined?(@credit_allocation)

        @credit_allocation = wallet.credit_allocations.find_by(trigger: :ongoing_balance)
      end

      def live?
        contract.open_for_wallet_credit? &&
          !wallet.discarded? &&
          wallet.terminated_at.nil? &&
          wallet.last_ongoing_balance_sync_at? &&
          credit_allocation.present?
      end

      def due?
        return false if automatic_top_up_pending?

        wallet.ongoing_balance_cents + pending_inbound_credit_cents <= credit_allocation.threshold_amount_cents
      end

      private

      attr_reader :wallet

      def automatic_top_up_pending?
        wallet.transactions.pending.allocation_type_ongoing_balance.exists?
      end

      def pending_inbound_credit_cents
        wallet.transactions.inbound.pending.sum(:credit_amount_cents)
      end
    end
  end
end
