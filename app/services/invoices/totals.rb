# frozen_string_literal: true

module Invoices
  # Computes the totals of an invoice from its other amounts, without changing it. The caller sets
  # each total in order: taxes are computed between the first one and the others, and read it.
  module Totals
    module_function

    def sub_total_excluding_taxes_amount_cents(invoice)
      invoice.fees_amount_cents - invoice.progressive_billing_credit_amount_cents -
        invoice.coupons_amount_cents - invoice.prepaid_credit_before_tax_amount_cents
    end

    def sub_total_including_taxes_amount_cents(invoice)
      invoice.sub_total_excluding_taxes_amount_cents + invoice.taxes_amount_cents
    end

    def total_amount_cents(invoice)
      invoice.sub_total_including_taxes_amount_cents - invoice.credit_notes_amount_cents
    end
  end
end
