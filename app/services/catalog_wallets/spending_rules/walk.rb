# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module Walk
      WalletSpend = Data.define(:wallet, :consumptions, :amount_cents)
      Result = Data.define(:wallet_spends, :unpaid_cents_by_fee)

      # Never assigns to an entry: the caller debits these same entries through the ledger.
      def self.call(entries_by_wallet:, dues:, invoice_caps: {})
        left = dues.each_with_object({}.compare_by_identity) { |(input, cents), hash| hash[input] = cents }
        remaining = Hash.new { |hash, entry| hash[entry] = entry.remaining_credit_amount_cents }.compare_by_identity
        invoice_left = Hash.new { |hash, invoice| hash[invoice] = invoice_caps.fetch(invoice) { invoice.total_amount_cents } }

        wallet_spends = entries_by_wallet.filter_map do |wallet, entries|
          rows = left.keys.flat_map { |input| take(input, entries, left, remaining, invoice_left) }
          if rows.any?
            WalletSpend.new(wallet:, consumptions: rows, amount_cents: rows.sum { it[:credit_amount_cents] })
          end
        end

        unpaid_cents_by_fee = left.each_with_object({}.compare_by_identity) { |(input, cents), hash| hash[input.fee] = cents }
        Result.new(wallet_spends:, unpaid_cents_by_fee:)
      end

      def self.take(input, entries, left, remaining, invoice_left)
        invoice = input.fee.invoice

        entries.each_with_object([]) do |entry, rows|
          payable = invoice ? [left[input], invoice_left[invoice]].min : left[input]
          break rows unless payable.positive?
          next unless remaining[entry].positive?
          next unless EntryEligibility.eligible?(entry, input)

          cents = [payable, remaining[entry]].min
          rows << {inbound_transaction: entry, fee: input.fee, credit_amount_cents: cents}
          left[input] -= cents
          remaining[entry] -= cents
          invoice_left[invoice] -= cents if invoice
        end
      end

      private_class_method :take
    end
  end
end
