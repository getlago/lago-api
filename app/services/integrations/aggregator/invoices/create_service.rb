# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class CreateService < BaseService
        Result = BaseResult[:invoice_id, :external_id]

        INVALID_LOGIN_ATTEMPT = "INVALID_LOGIN_ATTEMPT"
        QUICKBOOKS_FAULT_CODE = "Validation error"
        QUICKBOOKS_VALIDATION_FAULT = "ValidationFault"
        QUICKBOOKS_FAILURE_LOG = "QuickBooks invoice sync failed"

        def initialize(invoice:, find_first: false)
          @find_first = find_first
          super(invoice:)
        end

        def action_name
          case provider
          when "netsuite"
            "netsuite-create-invoice"
          when "xero"
            "xero-create-invoice"
          when "quickbooks"
            "quickbooks-create-invoice"
          end
        end

        def call
          return result unless integration
          return result unless integration.sync_invoices
          return result unless invoice.finalized?
          return result if invoice.product_catalog?
          return result if payload.integration_invoice
          return sync_to_quickbooks if provider == "quickbooks"

          throttle!(:anrok, :netsuite, :xero)

          response = trigger_action(payload.body)
          body = JSON.parse(response.body)

          if body.is_a?(Hash)
            process_hash_result(body)
          else
            process_string_result(body)
          end

          Rails.logger.info "Response body: #{body}"
          Rails.logger.info "External ID: #{result.external_id}"

          return result unless result.external_id

          Rails.logger.info "Creating integration resource with external ID: #{result.external_id}"

          create_integration_resource

          Rails.logger.info "Integration resource created. external ID: #{result.external_id}, invoice ID: #{invoice.id}"

          result
        rescue LagoHttpClient::HttpError => e
          raise RequestLimitError.new(e) if request_limit_error?(e)

          log_nango_failure(QUICKBOOKS_FAILURE_LOG, e, status: e.error_code) if provider == "quickbooks"
          raise_if_quickbooks_rate_limited!(e)

          fault_messages = quickbooks_fault_messages(e)
          if fault_messages
            return non_retryable_failure(QUICKBOOKS_FAULT_CODE, fault_messages.join(". ").presence || message(e))
          end

          code = code(e)
          message = message(e)

          deliver_error_webhook(customer:, code:, message:)

          raise e if retryable_error?(e)

          result.non_retryable_failure!(code:, message:)
        rescue Integrations::Aggregator::BasePayload::Failure => e
          non_retryable_failure(e.code, e.code.humanize)
        end

        def call_async
          return result.not_found_failure!(resource: "invoice") unless invoice

          # NOTE: find_first only drives the NetSuite reconcile. Other jobs are enqueued without it, so the
          # automatic create and the manual sync of one invoice have the same arguments and share one job lock.
          if integration && provider == "netsuite"
            ::Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:, find_first:)
          else
            ::Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:)
          end

          result.invoice_id = invoice.id
          result
        end

        private

        attr_reader :find_first

        def payload
          @payload ||= super
        end

        # An invoice already holding the number is looked up first: the one marked with the Lago note is linked,
        # any other is a conflict. Otherwise quickbooks-create-invoice creates the invoice with its tax in one call.
        def sync_to_quickbooks
          body = payload.body
          check_quickbooks_auto_apply_credit!

          existing = find_quickbooks_invoice
          return result if result.failure?

          result.external_id = existing ? existing["Id"].to_s : create_quickbooks_invoice(body)
          return result if result.failure?

          create_integration_resource
          queue_quickbooks_payments

          result
        end

        # A payment that succeeded before the invoice was linked was not sent: it is sent now. A payment request
        # payment is sent once the last of its invoices is linked.
        def queue_quickbooks_payments
          return unless integration.sync_payments

          synced_payment_ids = IntegrationResource.where(integration:, syncable_type: "Payment", resource_type: "payment")
            .select(:syncable_id)
          payments = Payment.where(payable: invoice).or(Payment.where(payable: invoice.payment_requests))
          payments.succeeded.where.not(id: synced_payment_ids).find_each do |payment|
            Integrations::Aggregator::Payments::CreateJob.perform_later(payment:)
          end
        end

        # Returns the QuickBooks invoice marked with the note of this Lago invoice, nil when no invoice holds the
        # number. Any other invoice holding the number is a conflict.
        def find_quickbooks_invoice
          throttle!(:quickbooks)

          records = quickbooks_query_records(quickbooks_invoice_query)
          return non_retryable_failure("invoice_lookup_failed", "QuickBooks invoice lookup failed") unless records

          records = records.grep(Hash)
          own = records.find { |record| record["PrivateNote"] == payload.private_note }
          return own if own
          return if records.empty?

          non_retryable_failure("number_conflict", "Another QuickBooks invoice already holds the number #{invoice.number}")
        end

        def quickbooks_invoice_query
          "SELECT Id, PrivateNote FROM Invoice WHERE DocNumber = #{quickbooks_quote(invoice.number)}"
        end

        def create_quickbooks_invoice(body)
          throttle!(:quickbooks)

          response = JSON.parse(trigger_action(body).body)
          id = response["id"] if response.is_a?(Hash)
          return id.to_s if id.present?

          non_retryable_failure("invoice_id_missing", "QuickBooks returned no invoice id")
          nil
        end

        def non_retryable_failure(code, message)
          deliver_error_webhook(customer:, code:, message:)
          result.non_retryable_failure!(code:, message:)
        end

        # The messages of the QuickBooks ValidationFault that Nango returns when QuickBooks refuses the invoice,
        # such as a currency the customer does not use. Sending it again cannot succeed, even when the fault
        # carries no message. Nil for every other fault, such as a SystemFault, which is left to the retry.
        def quickbooks_fault_messages(http_error)
          return unless provider == "quickbooks" && http_error.error_code.to_i.between?(400, 499)

          fault = quickbooks_fault(http_error)
          return unless fault&.dig("type") == QUICKBOOKS_VALIDATION_FAULT

          Array(fault["Error"]).filter_map { |error| quickbooks_error_message(error) if error.is_a?(Hash) }
        end

        # "Message: Detail" when the detail adds the reason.
        def quickbooks_error_message(error)
          message = error["Message"].presence
          detail = error["Detail"].presence
          return message || detail unless message && detail && detail != message

          "#{message}: #{detail}"
        end

        def create_integration_resource
          IntegrationResource.create!(
            organization_id: integration.organization_id,
            integration:,
            external_id: result.external_id,
            syncable_id: invoice.id,
            syncable_type: "Invoice",
            resource_type: :invoice
          )
        end

        def process_hash_result(body)
          external_id = body["succeededInvoices"]&.first.try(:[], "id")

          if external_id
            result.external_id = external_id
          else
            message = body["failedInvoices"].first["validation_errors"].map { |error| error["Message"] }.join(". ")
            code = "Validation error"

            deliver_error_webhook(customer:, code:, message:)
          end
        end

        def process_string_result(body)
          result.external_id = body
        end

        def retryable_error?(http_error)
          server_error = http_error.error_code.to_i >= 500 || http_error.error_code.to_i == 424
          server_error && !invalid_login_attempt_error?(http_error)
        end

        def invalid_login_attempt_error?(http_error)
          http_error.error_body.include?(INVALID_LOGIN_ATTEMPT)
        end
      end
    end
  end
end
