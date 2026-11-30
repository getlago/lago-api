# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class CreateService < BaseService
        Result = BaseResult[:invoice_id, :external_id]

        INVALID_LOGIN_ATTEMPT = "INVALID_LOGIN_ATTEMPT"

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

          throttle!(:anrok, :netsuite, :xero)
          throttle!(:quickbooks)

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

          IntegrationResource.create!(
            organization_id: integration.organization_id,
            integration:,
            external_id: result.external_id,
            syncable_id: invoice.id,
            syncable_type: "Invoice",
            resource_type: :invoice
          )

          Rails.logger.info "Integration resource created. external ID: #{result.external_id}, invoice ID: #{invoice.id}"

          result
        rescue LagoHttpClient::HttpError => e
          raise RequestLimitError.new(e) if request_limit_error?(e)
          raise_if_quickbooks_rate_limited!(e)

          code = code(e)
          message = message(e)

          deliver_error_webhook(customer:, code:, message:)

          raise e if retryable_error?(e)

          result.non_retryable_failure!(code:, message:)
        rescue Integrations::Aggregator::BasePayload::Failure => e
          deliver_error_webhook(customer:, code: e.code, message: e.code.humanize)
          result.non_retryable_failure!(code: e.code, message: e.code.humanize)
        end

        def call_async
          return result.not_found_failure!(resource: "invoice") unless invoice

          ::Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:, find_first:)

          result.invoice_id = invoice.id
          result
        end

        private

        attr_reader :find_first

        def process_hash_result(body)
          external_id = body["succeededInvoices"]&.first.try(:[], "id")

          if external_id
            result.external_id = external_id
          elsif quickbooks_currency_mismatch?(body)
            currency_mismatch_failure(body["failedInvoices"].first)
          else
            message = body["failedInvoices"].first["validation_errors"].map { |error| error["Message"] }.join(". ")
            code = "Validation error"

            deliver_error_webhook(customer:, code:, message:)
          end
        end

        # QuickBooks refuses an invoice whose currency differs from its customer's. Sending it again cannot succeed.
        def quickbooks_currency_mismatch?(body)
          provider == "quickbooks" && body["failedInvoices"].first["code"] == "currency_mismatch"
        end

        def currency_mismatch_failure(failed_invoice)
          code = "currency_mismatch"
          messages = Array(failed_invoice["validation_errors"]).map { |error| error["Message"] }
          message = messages.any? ? messages.join(". ") : code.humanize

          deliver_error_webhook(customer:, code:, message:)
          result.non_retryable_failure!(code:, message:)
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
