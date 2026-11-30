# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class CreateService < BaseService
        Result = BaseResult[:invoice_id, :external_id]

        INVALID_LOGIN_ATTEMPT = "INVALID_LOGIN_ATTEMPT"
        QUICKBOOKS_QUERY_ACTION = "query-entities"
        QUICKBOOKS_UPDATE_ACTION = "update-invoice"
        QUICKBOOKS_NEW_INVOICE_SYNC_TOKEN = "0"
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
            "create-invoice"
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
          return non_retryable_failure(QUICKBOOKS_FAULT_CODE, fault_messages.join(". ")) if fault_messages.any?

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

          ::Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:, find_first:)

          result.invoice_id = invoice.id
          result
        end

        private

        attr_reader :find_first

        def payload
          @payload ||= super
        end

        # QuickBooks invoices go through the default Nango actions: an invoice already holding the number is looked
        # up, create-invoice posts a new one without its tax fields, then update-invoice sends the full invoice.
        # The link is stored after the update only, so a failed update is retried from the lookup.
        def sync_to_quickbooks
          create_body = payload.create_body

          existing = find_quickbooks_invoice(create_body)
          return result if result.failure?

          if existing
            id = existing["Id"].to_s
            sync_token = existing["SyncToken"].to_s
          else
            id = create_quickbooks_invoice(create_body)
            return result if result.failure?

            sync_token = QUICKBOOKS_NEW_INVOICE_SYNC_TOKEN
          end

          throttle!(:quickbooks)
          trigger_action(payload.update_body(id:, sync_token:), action_name: QUICKBOOKS_UPDATE_ACTION)

          result.external_id = id
          create_integration_resource

          result
        end

        # Returns the QuickBooks invoice of this Lago invoice: the one marked with its private note, or one without
        # a note that create-invoice left before an update that did not succeed, on the same customer and date and
        # with the pre-tax total of the lines. Any other invoice holding the number is a conflict.
        def find_quickbooks_invoice(create_body)
          throttle!(:quickbooks)

          body = JSON.parse(trigger_action({query: quickbooks_invoice_query}, action_name: QUICKBOOKS_QUERY_ACTION).body)
          records = body["records"] if body.is_a?(Hash)
          return non_retryable_failure("invoice_lookup_failed", "QuickBooks invoice lookup failed") unless records.is_a?(Array)

          records = records.grep(Hash)
          own = records.find { |record| record["PrivateNote"] == payload.private_note }
          own ||= records.find { |record| left_by_create?(record, create_body) }
          return own if own
          return if records.empty?

          non_retryable_failure("number_conflict", "Another QuickBooks invoice already holds the number #{invoice.number}")
        end

        def left_by_create?(record, create_body)
          total = BigDecimal(record["TotalAmt"].to_s, exception: false)

          record["PrivateNote"].blank? &&
            record.dig("CustomerRef", "value").to_s == create_body.dig("customerRef", "value") &&
            record["TxnDate"].to_s == create_body["txnDate"] &&
            total == payload.pre_tax_total
        end

        def quickbooks_invoice_query
          "SELECT Id, SyncToken, PrivateNote, CustomerRef, TxnDate, TotalAmt FROM Invoice " \
            "WHERE DocNumber = #{quickbooks_quote(invoice.number)}"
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
        # such as a currency the customer does not use. Sending it again cannot succeed. Every other fault,
        # such as a SystemFault, is left to the retry.
        def quickbooks_fault_messages(http_error)
          return [] unless provider == "quickbooks" && http_error.error_code.to_i.between?(400, 499)

          fault = quickbooks_fault(http_error)
          return [] unless fault&.dig("type") == QUICKBOOKS_VALIDATION_FAULT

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
