# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    class DryRunService < BaseService
      Result = BaseResult[:wallet_spends, :unpaid_amount_cents]

      def initialize(fee_inputs:, tax_application:)
        @fee_inputs = fee_inputs
        @tax_application = tax_application
        super

        StageAmount.check_tax_application!(tax_application)
      end

      # Takes no lock: a caller that debits these rows holds Customers::LockService (:catalog_wallet)
      # around this call and the debit, so no other debit spends the same entries in between.
      def call
        walk = walk_stage
        result.wallet_spends = walk.wallet_spends
        result.unpaid_amount_cents = fees.each_with_object({}.compare_by_identity) do |fee, unpaid|
          unpaid[fee] = walk.unpaid_cents_by_fee.fetch(fee, 0)
        end

        result
      end

      private

      attr_reader :fee_inputs, :tax_application

      def walk_stage
        ActiveRecord::Associations::Preloader.new(
          records: fees.select(&:persisted?),
          associations: [:invoice, :true_up_parent_fee, {contract_rate_card: {rate_card: :product}}]
        ).call

        dues = StageAmount.call(fee_inputs, tax_application:)
        Walk.call(entries_by_wallet:, dues:)
      end

      def entries_by_wallet
        wallets = CatalogWallet
          .where(organization_id: organization_ids, contract_id: fees.filter_map(&:contract_id).uniq, tax_application:, terminated_at: nil)
          .in_spending_order
          .includes(:selectors, :contract)
          .to_a
        wallets_by_id = wallets.index_by(&:id)

        entries = CatalogWalletTransaction
          .where(organization_id: organization_ids, catalog_wallet_id: wallets_by_id.keys)
          .spendable
          .in_spending_order
          .to_a
        entries.each { it.association(:catalog_wallet).inversed_from(wallets_by_id.fetch(it.catalog_wallet_id)) }

        grouped = entries.group_by(&:catalog_wallet_id)
        wallets.index_with { grouped[it.id] || [] }
      end

      def fees
        @fees ||= fee_inputs.map(&:fee)
      end

      def organization_ids
        fees.map(&:organization_id).uniq
      end
    end
  end
end
