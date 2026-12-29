# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class CreateService < BaseService
        Result = BaseResult[:invoice_id, :external_id]

        CREDIT_NOTE_MISSING = "credit_note_missing"

        INVALID_LOGIN_ATTEMPT = "INVALID_LOGIN_ATTEMPT"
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
          return result if !invoice.finalized? && !(invoice.voided? && provider == "quickbooks")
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
          raise if e.code == CREDIT_NOTE_MISSING

          non_retryable_failure(e.code, e.code.humanize)
        end

        # Sent once the job stops waiting for the credit memos of the credit notes this invoice uses.
        def deliver_credit_note_missing_webhook
          deliver_error_webhook(customer:, code: CREDIT_NOTE_MISSING, message: "A credit note this invoice uses is not in QuickBooks")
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
        # any other is a conflict. An invoice sent without its number is looked up by the Lago note among the
        # customer's invoices of that date. Otherwise quickbooks-create-invoice creates the invoice with its tax in
        # one call.
        def sync_to_quickbooks
          return link_voided_quickbooks_invoice if invoice.voided?

          body = payload.body
          check_quickbooks_auto_apply_credit!

          # The credit memos are synced by their own job: wait for them rather than send the invoice without them.
          raise Integrations::Aggregator::BasePayload::Failure.new(nil, code: CREDIT_NOTE_MISSING) if payload.credit_memos_pending?

          existing = find_quickbooks_invoice
          return result if result.failure?

          result.external_id = existing ? existing["Id"].to_s : create_quickbooks_invoice(body)
          return result if result.failure?

          apply_quickbooks_credits
          return result if result.failure?

          create_integration_resource
          queue_quickbooks_payments
          # NOTE: The invoice was voided while it was being created, so the void found nothing to void.
          Integrations::Aggregator::Invoices::VoidJob.perform_later(invoice:) if Invoice.voided.exists?(id: invoice.id)

          result
        end

        # A create retried after the Lago invoice was voided: an earlier attempt may have created the QuickBooks invoice
        # without recording the link. That invoice is linked and voided. None is created.
        def link_voided_quickbooks_invoice
          existing = find_quickbooks_invoice
          return result if result.failure? || !existing

          result.external_id = existing["Id"].to_s
          create_integration_resource
          Integrations::Aggregator::Invoices::VoidJob.perform_later(invoice:)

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

        # Returns the QuickBooks invoice marked with the note of this Lago invoice, nil when there is none. Any other
        # invoice holding the number is a conflict.
        def find_quickbooks_invoice
          throttle!(:quickbooks)

          reference = payload.document_reference
          records = quickbooks_query_records(
            "SELECT Id, PrivateNote FROM Invoice WHERE #{quickbooks_document_filter(reference)}"
          )
          return non_retryable_failure("invoice_lookup_failed", "QuickBooks invoice lookup failed") unless records

          records = records.grep(Hash)
          own = records.find { |record| record["PrivateNote"] == payload.private_note }
          return own if own
          return if records.empty? || !reference["docNumber"]

          non_retryable_failure("number_conflict", "Another QuickBooks invoice already holds the number #{reference["docNumber"]}")
        end

        # The QuickBooks credit memo of each credit note credit this invoice uses, by credit. Nil when one is not
        # synced yet: the invoice is not sent, so its credits are never left out.
        # Each credit is applied once: the invoice link is recorded only after every credit is applied, so a retry
        # finds the applications already made by their notes.
        def apply_quickbooks_credits
          payload.credits_to_apply.each do |credit, credit_memo_id|
            input = payload.credit_application_body(credit:, invoice_id: result.external_id, credit_memo_id:)

            throttle!(:quickbooks)
            next if existing_quickbooks_payment_id(input, lookup_failure_code: "credit_application_lookup_failed")

            throttle!(:quickbooks)
            response = JSON.parse(trigger_action(input, action_name: "create-payment").body)
            next if response.is_a?(Hash) && response["id"].present?

            return non_retryable_failure("credit_application_id_missing", "QuickBooks returned no credit application id")
          end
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
