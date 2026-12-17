# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module StageAmount
      def self.call(fee_inputs, tax_application:, coverage_by_fee: {}, tax_by_fee: {})
        check_tax_application!(tax_application)

        booked_tax = Hash.new { |taxes, invoice| taxes[invoice] = invoice.booked_tax_by_fee }
        credited = Hash.new { |shares, invoice| shares[invoice] = credited_by_fee(invoice) }
        ranked = fee_inputs
          .map { |input| input.with(ranking_amount: precise_amount(input.fee, tax_application, booked_tax, credited, coverage_by_fee, tax_by_fee)) }

        round_per_invoice(FeeOrder.sort(ranked))
      end

      def self.check_tax_application!(tax_application)
        return if CatalogWalletSettings::TAX_APPLICATIONS.value?(tax_application)

        raise ArgumentError,
          "Invalid tax_application: #{tax_application}. Valid values are: #{CatalogWalletSettings::TAX_APPLICATIONS.values.join(", ")}"
      end

      def self.precise_amount(fee, tax_application, booked_tax, credited, coverage_by_fee, tax_by_fee)
        if tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]
          fee.sub_total_excluding_taxes_amount_cents
        else
          # A fee its invoice has not booked yet, such as one built outside `invoice.fees`, keeps its own tax and credit.
          tax = tax_by_fee.fetch(fee) { fee.invoice ? booked_tax[fee.invoice].fetch(fee, fee.taxes_amount_cents) : fee.taxes_amount_cents }
          credit = fee.invoice ? credited[fee.invoice].fetch(fee, fee.precise_credit_notes_amount_cents) : fee.precise_credit_notes_amount_cents
          fee.sub_total_excluding_taxes_amount_cents - coverage_by_fee.fetch(fee, 0) + tax - credit
        end
      end

      # Credits::CreditNoteService spreads each credit by the fees' amounts after their own rounded tax and stores the
      # shares rounded, so they can add up to more or less than the invoice was credited. Spread again from the invoice's
      # credit by the same weights, the fees owe what the invoice does, to the half cent.
      def self.credited_by_fee(invoice)
        weights = invoice.fees.index_with { it.amount_cents - it.precise_coupons_amount_cents + it.taxes_amount_cents }
        total = weights.values.sum

        if total.positive? && invoice.credit_notes_amount_cents.positive?
          weights.transform_values { invoice.credit_notes_amount_cents * it / total }
        else
          {}
        end
      end

      def self.round_per_invoice(sorted_inputs)
        running = Hash.new(0)

        amounts = sorted_inputs.each_with_object({}.compare_by_identity) do |input, rounded_amounts|
          invoice = input.fee.invoice
          rounded_amounts[input] = (running[invoice] + input.ranking_amount).round - running[invoice].round
          running[invoice] += input.ranking_amount
        end
        # Dropped only after the rounding: FeeOrder ranks by amount first, so a fee left at 0 or below
        # comes after every fee of its invoice that owes something and never shifts their rounding.
        amounts.delete_if { |_input, amount| amount <= 0 }
      end

      private_class_method :precise_amount, :credited_by_fee, :round_per_invoice
    end
  end
end
