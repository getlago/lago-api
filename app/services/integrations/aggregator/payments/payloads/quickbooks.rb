# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      module Payloads
        # The input of Nango's create-payment action: the payment against the synced invoices it pays, marked with the
        # Lago note.
        class Quickbooks < BasePayload
          def body
            {
              "CustomerRef" => {"value" => integration_customer.external_customer_id},
              "TotalAmt" => money(payment.amount_cents),
              "TxnDate" => payment.created_at.utc.to_date.iso8601,
              "PrivateNote" => "Lago Payment: #{payment.id}",
              "Line" => invoice_shares.map do |paid_invoice, amount_cents|
                {
                  "Amount" => money(amount_cents),
                  "LinkedTxn" => [{"TxnId" => external_invoice_id(paid_invoice), "TxnType" => "Invoice"}]
                }
              end
            }.merge(deposit_account)
          end

          private

          # Each invoice with the amount paid on it. A payment request keeps no split, so each invoice gets what it
          # still owed, and the shares must add up to the payment.
          def invoice_shares
            return [[invoice, payment.amount_cents]] unless invoice.is_a?(PaymentRequest)

            shares = invoice.invoices.map { |paid_invoice| [paid_invoice, owed_amount_cents(paid_invoice)] }
            raise Failure.new(nil, code: "payment_split_mismatch") if shares.sum(&:last) != payment.amount_cents

            shares
          end

          # The invoice total, less its credit note offsets and the payments made on it directly.
          def owed_amount_cents(paid_invoice)
            paid_invoice.total_amount_cents - paid_invoice.offset_amount_cents -
              paid_invoice.payments.where(payable_payment_status: :succeeded).sum(:amount_cents)
          end

          def external_invoice_id(paid_invoice)
            resource = IntegrationResource.find_by(integration:, syncable: paid_invoice, resource_type: "invoice")
            resource&.external_id || raise(Failure.new(nil, code: "invoice_missing"))
          end

          # Without an account mapping, QuickBooks deposits the payment to Undeposited Funds.
          def deposit_account
            account_id = account_item&.external_id
            account_id ? {"DepositToAccountRef" => {"value" => account_id}} : {}
          end

          # Integer cents as a JSON number in currency units: 10007 is 100.07, 200 is 2.
          def money(amount_cents)
            value = BigDecimal(amount_cents) / Money::Currency.new(payment.amount_currency).subunit_to_unit
            value.frac.zero? ? value.to_i : value.to_f
          end
        end
      end
    end
  end
end
