# frozen_string_literal: true

module Integrations
  module Aggregator
    module CreditNotes
      class CreateService < Integrations::Aggregator::Invoices::BaseService
        Result = BaseResult[:credit_note_id, :external_id]

        def initialize(credit_note:)
          @credit_note = credit_note

          super(invoice:)
        end

        def action_name
          case provider
          when "netsuite"
            "netsuite-create-credit-note"
          when "xero"
            "xero-create-credit-note"
          when "quickbooks"
            "quickbooks-create-credit-memo"
          end
        end

        # Failures that pass once QuickBooks or Lago catch up, so the job retries them: the invoice is synced, a
        # lookup answers, or "Automatically apply credits" is turned off.
        RETRIED_QUICKBOOKS_FAILURES = %w[
          invoice_missing offset_lookup_failed quickbooks_auto_apply_credit_on quickbooks_preferences_lookup_failed
        ].freeze

        def call
          return result unless integration
          return result unless integration.sync_credit_notes
          return result unless credit_note.finalized?
          return result if invoice.product_catalog?
          return result if payload.integration_credit_note
          return sync_to_quickbooks if provider == "quickbooks"

          throttle!(:anrok, :netsuite, :xero)

          response = trigger_action(payload.body)
          body = JSON.parse(response.body)

          if body.is_a?(Hash)
            process_hash_result(body)
          else
            process_string_result(body)
          end

          return result unless result.external_id

          create_integration_resource

          result
        rescue LagoHttpClient::HttpError => e
          raise RequestLimitError.new(e) if request_limit_error?(e)
          raise_if_quickbooks_rate_limited!(e)

          fault_messages = quickbooks_fault_messages(e)
          if fault_messages
            deliver_error_webhook(customer:, code: QUICKBOOKS_FAULT_CODE, message: fault_messages.join(". ").presence || message(e))
            return result
          end

          code = code(e)
          message = message(e)

          deliver_error_webhook(customer:, code:, message:)

          return result unless [500, 424].include?(e.error_code.to_i)

          raise e
        rescue Integrations::Aggregator::BasePayload::Failure => e
          raise if provider == "quickbooks" && RETRIED_QUICKBOOKS_FAILURES.include?(e.code)

          deliver_error_webhook(customer:, code: e.code, message: e.code.humanize)
          result
        end

        def call_async
          return result.not_found_failure!(resource: "credit_note") unless credit_note

          ::Integrations::Aggregator::CreditNotes::CreateJob.perform_later(credit_note:)

          result.credit_note_id = credit_note.id
          result
        end

        private

        attr_reader :credit_note

        delegate :customer, :invoice, to: :credit_note, allow_nil: true

        def payload
          Integrations::Aggregator::CreditNotes::Payloads::Factory.new_instance(
            integration_customer:,
            credit_note:
          )
        end

        # A credit memo already holding the number is looked up first: the one marked with the Lago note is linked,
        # any other is a conflict. Otherwise quickbooks-create-credit-memo creates it with its tax in one call.
        def sync_to_quickbooks
          quickbooks_payload = payload
          body = quickbooks_payload.body
          check_quickbooks_auto_apply_credit!

          if credit_note.offset_amount_cents.positive?
            invoice_id = quickbooks_invoice_id
            raise Integrations::Aggregator::BasePayload::Failure.new(nil, code: "invoice_missing") unless invoice_id
          end

          throttle!(:quickbooks)
          records = quickbooks_query_records(
            "SELECT Id, PrivateNote FROM CreditMemo WHERE DocNumber = #{quickbooks_quote(credit_note.number)}"
          )
          return quickbooks_failure("credit_memo_lookup_failed", "QuickBooks credit memo lookup failed") unless records

          records = records.grep(Hash)
          own = records.find { |record| record["PrivateNote"] == quickbooks_payload.private_note }
          if own.nil? && records.any?
            return quickbooks_failure(
              "number_conflict", "Another QuickBooks credit memo already holds the number #{credit_note.number}"
            )
          end

          if own.nil? && quickbooks_payload.credit_used_on_quickbooks_invoice?(credit_note)
            return quickbooks_failure(
              "credit_already_used", "A credit of this credit note is already on the Credit notes line of a QuickBooks invoice"
            )
          end

          result.external_id = own ? own["Id"].to_s : create_quickbooks_credit_memo(body)
          return result unless result.external_id
          return result if invoice_id && !apply_quickbooks_offset(quickbooks_payload, invoice_id)

          create_integration_resource

          result
        end

        # The link is recorded only once the offset is applied, so a retry finds the memo by its note, then the
        # offset payment by its own note, and applies nothing twice.
        def apply_quickbooks_offset(quickbooks_payload, invoice_id)
          input = quickbooks_payload.offset_payment_body(credit_memo_id: result.external_id, invoice_id:)

          throttle!(:quickbooks)
          return true if existing_quickbooks_payment_id(input, lookup_failure_code: "offset_lookup_failed")

          throttle!(:quickbooks)
          response = JSON.parse(trigger_action(input, action_name: "create-payment").body)
          return true if response.is_a?(Hash) && response["id"].present?

          quickbooks_failure("offset_payment_id_missing", "QuickBooks returned no offset payment id")
          false
        end

        def quickbooks_invoice_id
          IntegrationResource.find_by(integration:, syncable: invoice, resource_type: "invoice")&.external_id
        end

        def create_quickbooks_credit_memo(body)
          throttle!(:quickbooks)

          response = JSON.parse(trigger_action(body).body)
          id = response["id"] if response.is_a?(Hash)
          return id.to_s if id.present?

          quickbooks_failure("credit_memo_id_missing", "QuickBooks returned no credit memo id")
          nil
        end

        def quickbooks_failure(code, message)
          deliver_error_webhook(customer:, code:, message:)
          result
        end

        def create_integration_resource
          IntegrationResource.create!(
            organization_id: integration.organization_id,
            integration:,
            external_id: result.external_id,
            syncable_id: credit_note.id,
            syncable_type: "CreditNote",
            resource_type: :credit_note
          )
        end

        def process_hash_result(body)
          external_id = body["succeededCreditNotes"]&.first.try(:[], "id")

          if external_id
            result.external_id = external_id
          else
            message = body["failedCreditNotes"].first["validation_errors"].map { |error| error["Message"] }.join(". ")
            code = "Validation error"

            deliver_error_webhook(customer:, code:, message:)
          end
        end

        def process_string_result(body)
          result.external_id = body
        end
      end
    end
  end
end
