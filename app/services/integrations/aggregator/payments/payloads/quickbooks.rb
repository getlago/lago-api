# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      module Payloads
        # The input of Nango's create-payment action: the payment against the synced invoices it pays, marked with the
        # Lago note.
        class Quickbooks < BasePayload
          include Integrations::Aggregator::QuickbooksAmounts

          def body
            {
              "CustomerRef" => {"value" => integration_customer.external_customer_id},
              "TotalAmt" => money(payment.amount_cents),
              "TxnDate" => txn_date.iso8601,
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
          # still owed. A payment above the shares (a manual payment or a credit note landed while the request was
          # pending) leaves the rest unapplied on the customer in QuickBooks. A payment below them can't be split.
          # An invoice that owes nothing more (paid by hand or offset while the request was pending) gets no line:
          # QuickBooks refuses a negative amount.
          def invoice_shares
            return [[invoice, payment.amount_cents]] unless invoice.is_a?(PaymentRequest)

            shares = invoice.invoices.order(:issuing_date, :created_at)
              .map { |paid_invoice| [paid_invoice, owed_amount_cents(paid_invoice)] }
              .select { |_paid_invoice, amount_cents| amount_cents.positive? }
            raise Failure.new(nil, code: "payment_split_mismatch") if shares.sum(&:last) > payment.amount_cents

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

          # Without an account mapping, QuickBooks deposits the payment to Undeposited Funds. The fallback item is a
          # QuickBooks item, not an account, so it never stands in for the mapping.
          def deposit_account
            account_id = lookup_collection_mapping(:account, with_fallback_item: false)&.external_id
            account_id ? {"DepositToAccountRef" => {"value" => account_id}} : {}
          end

          # The payment day for the customer. A manual payment sent with a date only is stored at midnight UTC, and
          # that date is the one the user entered.
          def txn_date
            created_at = payment.created_at
            return created_at.utc.to_date if payment.payment_type_manual? && created_at.utc.seconds_since_midnight.zero?

            created_at.in_time_zone(customer.applicable_timezone).to_date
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
