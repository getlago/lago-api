# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      module Payloads
        # The input of Nango's create-payment action: the payment against the synced invoice, marked with the Lago note.
        class Quickbooks < BasePayload
          def body
            amount = money(payment.amount_cents)

            {
              "CustomerRef" => {"value" => integration_customer.external_customer_id},
              "TotalAmt" => amount,
              "TxnDate" => payment.created_at.utc.to_date.iso8601,
              "PrivateNote" => "Lago Payment: #{payment.id}",
              "Line" => [
                {
                  "Amount" => amount,
                  "LinkedTxn" => [{"TxnId" => integration_invoice.external_id, "TxnType" => "Invoice"}]
                }
              ]
            }.merge(deposit_account)
          end

          private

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
