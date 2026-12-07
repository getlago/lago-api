# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    class ComputeService < BaseService
      Result = BaseResult[:wallet_spends, :unpaid_amount_cents, :absorptions]

      # absorbing_wallet_ids is for the ongoing-balance estimate only: absorbed cents count as paid in
      # unpaid_amount_cents without any row, so a caller that debits the rows never passes it.
      def initialize(fee_inputs:, tax_application:, absorbing_wallet_ids: [], coverage_by_fee: {}, tax_by_fee: {}, invoice_caps: {})
        @fee_inputs = fee_inputs
        @tax_application = tax_application
        @absorbing_wallet_ids = absorbing_wallet_ids
        @coverage_by_fee = coverage_by_fee
        @tax_by_fee = tax_by_fee
        @invoice_caps = invoice_caps
        super

        StageAmount.check_tax_application!(tax_application)
      end

      # Takes no lock: a caller that debits these rows holds Customers::LockService (:catalog_wallet)
      # around this call and the debit, so no other debit spends the same entries in between.
      def call
        walk = walk_stage
        result.wallet_spends = walk.wallet_spends
        result.absorptions = walk.absorptions
        result.unpaid_amount_cents = fees.each_with_object({}.compare_by_identity) do |fee, unpaid|
          unpaid[fee] = walk.unpaid_cents_by_fee.fetch(fee, 0)
        end

        result
      end

      private

      attr_reader :fee_inputs, :tax_application, :absorbing_wallet_ids, :coverage_by_fee, :tax_by_fee, :invoice_caps

      def walk_stage
        ActiveRecord::Associations::Preloader.new(
          records: fees,
          associations: [:invoice, :true_up_parent_fee, {contract_rate_card: {rate_card: :product}}]
        ).call

        dues = StageAmount.call(contract_inputs, tax_application:, coverage_by_fee:, tax_by_fee:)
        wallets = entries_by_wallet
        absorbing_wallets = wallets.keys.select { absorbing_wallet_ids.include?(it.id) }
        Walk.call(entries_by_wallet: wallets, dues:, absorbing_wallets:, invoice_caps: stage_caps(dues))
      end

      # The before-tax stage runs before the invoice's taxes and totals are computed, so its total cannot cap it:
      # an invoice is then capped at what its fees are due in the stage, unless the caller gives a cap.
      def stage_caps(dues)
        return invoice_caps unless tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]

        due_by_invoice = dues.each_with_object(Hash.new(0)) do |(input, cents), totals|
          totals[input.fee.invoice] += cents if input.fee.invoice
        end
        due_by_invoice.merge(invoice_caps)
      end

      def entries_by_wallet
        wallets = CatalogWallet
          .where(organization_id: organization_ids, contract_id: fees.filter_map(&:contract_id).uniq, tax_application:)
          .not_terminated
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
        @fees ||= contract_inputs.map(&:fee)
      end

      # Only a contract's product fees are paid from its wallets: a credit purchase fee on the invoice is left out.
      def contract_inputs
        @contract_inputs ||= fee_inputs.select { it.fee.product? && it.fee.contract_id.present? }
      end

      def organization_ids
        fees.map(&:organization_id).uniq
      end
    end
  end
end
