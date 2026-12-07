# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      class CreateService < Integrations::Aggregator::Invoices::BaseService
        Result = BaseResult[:payment_id, :external_id]

        def initialize(payment:)
          @payment = payment

          super(invoice:)
        end

        def action_name
          case provider
          when "netsuite"
            "netsuite-create-payment"
          when "xero"
            "xero-create-payment"
          when "quickbooks"
            "create-payment"
          end
        end

        # Failures that pass once QuickBooks or the Lago data catch up, so the job retries them: the invoice is
        # synced, the lookup answers, or "Automatically apply credits" is turned off. There is no manual payment sync.
        RETRIED_QUICKBOOKS_FAILURES = %w[
          invoice_missing payment_lookup_failed quickbooks_auto_apply_credit_on quickbooks_preferences_lookup_failed
        ].freeze

        def call
          return result unless integration
          return result unless integration.sync_payments
          return result unless paid_invoices.all?(&:finalized?)
          return result if paid_invoices.any?(&:product_catalog?)
          return result if invoice.is_a?(PaymentRequest) && provider != "quickbooks"
          # The QuickBooks invoice sync queues the payment once it links the last invoice the payment pays.
          return result if provider == "quickbooks" && !invoices_synced?
          return result if payload.integration_payment

          throttle!(:netsuite, :xero, :quickbooks)

          input = payload.body
          check_quickbooks_auto_apply_credit! if provider == "quickbooks"
          result.external_id = existing_quickbooks_payment_id(input) if provider == "quickbooks"
          send_payment(input) unless result.external_id

          return result unless result.external_id

          IntegrationResource.create!(
            organization_id: integration.organization_id,
            integration:,
            external_id: result.external_id,
            syncable_id: payment.id,
            syncable_type: "Payment",
            resource_type: :payment
          )

          result
        rescue LagoHttpClient::HttpError => e
          raise RequestLimitError.new(e) if request_limit_error?(e)
          raise_if_quickbooks_rate_limited!(e)

          code = code(e)
          message = message(e)

          deliver_error_webhook(customer:, code:, message:)

          return result unless [500, 424].include?(e.error_code.to_i)

          raise e
        rescue Integrations::Aggregator::BasePayload::Failure => e
          raise if provider != "quickbooks" || RETRIED_QUICKBOOKS_FAILURES.include?(e.code)

          deliver_error_webhook(customer:, code: e.code, message: e.code.humanize)
          result
        end

        def call_async
          return result.not_found_failure!(resource: "payment") unless payment

          ::Integrations::Aggregator::Payments::CreateJob.perform_later(payment:)

          result.payment_id = payment.id
          result
        end

        private

        attr_reader :payment

        delegate :customer, to: :payment, allow_nil: true

        def invoice
          payment&.payable
        end

        def send_payment(input)
          throttle!(:quickbooks)

          body = JSON.parse(trigger_action(input).body)

          if body.is_a?(Hash)
            process_hash_result(body)
          else
            process_string_result(body)
          end
        end

        # create-payment takes no request id, so a payment that a lost response already created is found by its
        # Lago note among the customer's QuickBooks payments of that date.
        def existing_quickbooks_payment_id(input)
          records = quickbooks_query_records(
            "SELECT Id, PrivateNote FROM Payment WHERE CustomerRef = #{quickbooks_quote(input.dig("CustomerRef", "value"))} " \
            "AND TxnDate = #{quickbooks_quote(input["TxnDate"])}"
          )
          raise Integrations::Aggregator::BasePayload::Failure.new(nil, code: "payment_lookup_failed") unless records

          records.grep(Hash).find { |record| record["PrivateNote"] == input["PrivateNote"] }&.dig("Id")&.to_s
        end

        # A payment request pays all its invoices with one payment.
        def paid_invoices
          invoice.is_a?(PaymentRequest) ? invoice.invoices : [invoice]
        end

        def invoices_synced?
          synced = IntegrationResource.where(integration:, syncable_type: "Invoice", syncable_id: paid_invoices.map(&:id), resource_type: "invoice")
          synced.distinct.count(:syncable_id) == paid_invoices.size
        end

        def payload
          Integrations::Aggregator::Payments::Payloads::Factory.new_instance(integration:, payment:)
        end

        def process_hash_result(body)
          return process_quickbooks_result(body) if provider == "quickbooks"

          external_id = body["succeededPayment"]&.first.try(:[], "id")

          if external_id
            result.external_id = external_id
          else
            message = body["failedPayments"].first["validation_errors"].map { |error| error["Message"] }.join(". ")
            code = "Validation error"

            deliver_error_webhook(customer:, code:, message:)
          end
        end

        # Nango's create-payment action returns the QuickBooks payment itself.
        def process_quickbooks_result(body)
          result.external_id = body["id"]&.to_s.presence
          return if result.external_id

          deliver_error_webhook(customer:, code: "payment_id_missing", message: "QuickBooks returned no payment id")
        end

        def process_string_result(body)
          result.external_id = body
        end
      end
    end
  end
end
