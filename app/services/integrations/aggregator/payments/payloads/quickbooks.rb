# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      module Payloads
        # The input of Nango's create-payment action: the payment against the synced invoice, marked with the Lago note.
        class Quickbooks < BasePayload
          include Integrations::Aggregator::QuickbooksAmounts

          def body
            amount = money(payment.amount_cents)

            {
              "CustomerRef" => {"value" => integration_customer.external_customer_id},
              "TotalAmt" => amount,
              "TxnDate" => payment.created_at.in_time_zone(customer.applicable_timezone).to_date.iso8601,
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

          # Without an account mapping, QuickBooks deposits the payment to Undeposited Funds. The fallback item is a
          # QuickBooks item, not an account, so it never stands in for the mapping.
          def deposit_account
            account_id = lookup_collection_mapping(:account, with_fallback_item: false)&.external_id
            account_id ? {"DepositToAccountRef" => {"value" => account_id}} : {}
          end

          def money(amount_cents)
            quickbooks_amount(amount_cents, Money::Currency.new(payment.amount_currency))
          end

          def customer
            invoice.customer
          end
        end
      end
    end
  end
end
