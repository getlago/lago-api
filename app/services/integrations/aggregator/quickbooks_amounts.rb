# frozen_string_literal: true

module Integrations
  module Aggregator
    # Amounts and documents as QuickBooks takes them, shared by the invoice, credit note and payment payloads so
    # a payment line matches the invoice balance it pays and every document follows the same rules.
    module QuickbooksAmounts
      MAX_CURRENCY_DECIMALS = 2
      MAX_DOCUMENT_NUMBER_LENGTH = 21

      # The amounts start from integer cents divided by the subunit, so the subunit must be a power of ten.
      def supported_currency?(currency)
        currency.exponent <= MAX_CURRENCY_DECIMALS && currency.subunit_to_unit == 10**currency.exponent
      end

      def document_number_too_long?(number)
        number.length > MAX_DOCUMENT_NUMBER_LENGTH
      end

      # A zero-amount payment that applies a credit memo to an invoice, QuickBooks' own way to use a credit. Its
      # private note is how a retry finds it, since create-payment takes no request id.
      def quickbooks_credit_application(customer_id:, txn_date:, private_note:, amount:, invoice_id:, credit_memo_id:)
        {
          "CustomerRef" => {"value" => customer_id},
          "TotalAmt" => 0,
          "TxnDate" => txn_date,
          "PrivateNote" => private_note,
          "Line" => [
            {"Amount" => amount, "LinkedTxn" => [{"TxnId" => invoice_id, "TxnType" => "Invoice"}]},
            {"Amount" => amount, "LinkedTxn" => [{"TxnId" => credit_memo_id, "TxnType" => "CreditMemo"}]}
          ]
        }
      end

      # True once an invoice linked in QuickBooks used a credit of the credit note. With no credit memo then, the
      # credit went on the invoice's "Credit notes" line: a memo created now would count the credit twice.
      def credit_used_on_quickbooks_invoice?(credit_note)
        IntegrationResource.exists?(
          integration:,
          syncable_type: "Invoice",
          resource_type: "invoice",
          syncable_id: Credit.where(credit_note:).select(:invoice_id)
        )
      end

      def failure(code)
        Integrations::Aggregator::BasePayload::Failure.new(nil, code:)
      end

      # Integer cents as a JSON number in currency units, divided as a BigDecimal: 10007 is 100.07, 10000 is 100.
      def quickbooks_amount(amount_cents, currency)
        json_number(BigDecimal(amount_cents) / currency.subunit_to_unit)
      end

      # An Integer when whole, otherwise the Float that prints as the same decimal, since a BigDecimal is
      # serialized as a JSON string.
      def json_number(value)
        value.frac.zero? ? value.to_i : value.to_f
      end
    end
  end
end
