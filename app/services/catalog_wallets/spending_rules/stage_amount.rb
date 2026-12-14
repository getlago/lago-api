# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module StageAmount
      def self.call(fee_inputs, tax_application:)
        check_tax_application!(tax_application)

        booked_tax = Hash.new { |taxes, invoice| taxes[invoice] = invoice.booked_tax_by_fee }
        credit_note_scales = Hash.new { |scales, invoice| scales[invoice] = credit_note_scale(invoice) }
        ranked = fee_inputs
          .map { |input| input.with(ranking_amount: precise_amount(input.fee, tax_application, booked_tax, credit_note_scales)) }

        round_per_invoice(FeeOrder.sort(ranked))
      end

      def self.check_tax_application!(tax_application)
        return if CatalogWalletSettings::TAX_APPLICATIONS.value?(tax_application)

        raise ArgumentError,
          "Invalid tax_application: #{tax_application}. Valid values are: #{CatalogWalletSettings::TAX_APPLICATIONS.values.join(", ")}"
      end

      def self.precise_amount(fee, tax_application, booked_tax, credit_note_scales)
        if tax_application == CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]
          fee.sub_total_excluding_taxes_amount_cents
        elsif fee.invoice
          # A fee its invoice has not booked yet, such as one built outside `invoice.fees`, keeps its own tax.
          tax = booked_tax[fee.invoice].fetch(fee, fee.taxes_amount_cents)
          fee.sub_total_excluding_taxes_amount_cents + tax - fee.precise_credit_notes_amount_cents * credit_note_scales[fee.invoice]
        else
          fee.sub_total_excluding_taxes_amount_cents + fee.taxes_amount_cents - fee.precise_credit_notes_amount_cents
        end
      end

      # Credits::CreditNoteService spreads a credit over each fee's own rounded tax, so the fees' shares can add up to
      # more or less than the invoice was credited: scaled to it, the fees owe what the invoice does.
      def self.credit_note_scale(invoice)
        shares = invoice.fees.sum(&:precise_credit_notes_amount_cents)

        if shares.positive? && invoice.credit_notes_amount_cents.positive?
          invoice.credit_notes_amount_cents / shares
        else
          BigDecimal(1)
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

      private_class_method :precise_amount, :credit_note_scale, :round_per_invoice
    end
  end
end
