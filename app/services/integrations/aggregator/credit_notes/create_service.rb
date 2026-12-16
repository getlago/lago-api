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
          return sync_to_quickbooks if provider == "quickbooks"
          return result if payload.integration_credit_note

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

        # The credit and the offset go to one credit memo, the refund to one refund receipt. Each document is linked
        # once synced, so a retry only sends what is missing.
        def sync_to_quickbooks
          quickbooks_payload = payload
          resource_types = credit_note.quickbooks_resource_types
          sync_credit_memo = resource_types.include?("credit_note") && !quickbooks_payload.integration_credit_note
          sync_refund_receipt = resource_types.include?("refund_receipt") && !quickbooks_payload.integration_refund_receipt
          return result unless sync_credit_memo || sync_refund_receipt

          credit_memo_body = quickbooks_payload.body if sync_credit_memo
          refund_receipt_body = quickbooks_payload.refund_receipt_body if sync_refund_receipt
          check_quickbooks_auto_apply_credit!

          return result if sync_credit_memo && !sync_quickbooks_credit_memo(quickbooks_payload, credit_memo_body)

          sync_quickbooks_refund_receipt(quickbooks_payload, refund_receipt_body) if sync_refund_receipt
          result
        end

        def sync_quickbooks_credit_memo(quickbooks_payload, body)
          if credit_note.offset_amount_cents.positive?
            invoice_id = quickbooks_invoice_id
            raise Integrations::Aggregator::BasePayload::Failure.new(nil, code: "invoice_missing") unless invoice_id
          end

          # An invoice synced before the memo existed sent the credit on its Credit notes line: a memo created now
          # would count it twice. The refund receipt is its own document and is still sent.
          credit_used = quickbooks_payload.credit_used_on_quickbooks_invoice?(credit_note)
          credit_memo_id = quickbooks_document_id(
            "CreditMemo", "credit memo", quickbooks_payload.private_note, body, action_name, create: !credit_used
          )
          unless credit_memo_id
            return false unless credit_used

            quickbooks_failure(
              "credit_already_used", "A credit of this credit note is already on the Credit notes line of a QuickBooks invoice"
            )
            return true
          end

          result.external_id = credit_memo_id
          return false if invoice_id && !apply_quickbooks_offset(quickbooks_payload, invoice_id)

          create_integration_resource(:credit_note, credit_memo_id)
          true
        end

        def sync_quickbooks_refund_receipt(quickbooks_payload, body)
          refund_receipt_id = quickbooks_document_id(
            "RefundReceipt", "refund receipt", quickbooks_payload.refund_private_note, body, "quickbooks-create-refund-receipt"
          )
          return unless refund_receipt_id

          result.external_id ||= refund_receipt_id
          create_integration_resource(:refund_receipt, refund_receipt_id)
        end

        # A document already holding the number is looked up first: the one marked with the Lago note is linked,
        # any other is a conflict. A document sent without its number is looked up by the Lago note among the
        # customer's documents of that date. Otherwise the action creates it with its tax in one call.
        def quickbooks_document_id(entity, label, private_note, body, document_action_name, create: true)
          code = label.tr(" ", "_")

          throttle!(:quickbooks)
          records = quickbooks_query_records("SELECT Id, PrivateNote FROM #{entity} WHERE #{quickbooks_document_filter(body)}")
          return quickbooks_failure("#{code}_lookup_failed", "QuickBooks #{label} lookup failed") unless records

          records = records.grep(Hash)
          own = records.find { |record| record["PrivateNote"] == private_note }
          return own["Id"].to_s if own
          if body["docNumber"] && records.any?
            return quickbooks_failure("number_conflict", "Another QuickBooks #{label} already holds the number #{credit_note.number}")
          end

          return unless create

          throttle!(:quickbooks)
          response = JSON.parse(trigger_action(body, action_name: document_action_name).body)
          id = response["id"] if response.is_a?(Hash)
          return id.to_s if id.present?

          quickbooks_failure("#{code}_id_missing", "QuickBooks returned no #{label} id")
        end

        def quickbooks_document_filter(body)
          return "DocNumber = #{quickbooks_quote(body["docNumber"])}" if body["docNumber"]

          "CustomerRef = #{quickbooks_quote(body.dig("customerRef", "value"))} AND TxnDate = #{quickbooks_quote(body["txnDate"])}"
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
        end

        def quickbooks_invoice_id
          IntegrationResource.find_by(integration:, syncable: invoice, resource_type: "invoice")&.external_id
        end

        # Sends the error webhook. Returns nil, so callers stop.
        def quickbooks_failure(code, message)
          deliver_error_webhook(customer:, code:, message:)
          nil
        end

        def create_integration_resource(resource_type = :credit_note, external_id = result.external_id)
          IntegrationResource.create!(
            organization_id: integration.organization_id,
            integration:,
            external_id:,
            syncable_id: credit_note.id,
            syncable_type: "CreditNote",
            resource_type:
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
