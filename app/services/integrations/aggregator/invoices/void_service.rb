# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      # NOTE: Voids the QuickBooks invoice of a voided Lago invoice. QuickBooks keeps the invoice and its number with
      #       zero amounts, and turns a linked payment into unapplied credit. Other providers are not voided.
      #       quickbooks-void-invoice returns an invoice already voided as is, so a retry voids it once.
      class VoidService < BaseService
        Result = BaseResult[:external_id]

        QUICKBOOKS_FAILURE_LOG = "QuickBooks invoice void failed"
        VOID_FAILED = "void_failed"

        def action_name
          "quickbooks-void-invoice"
        end

        def call
          return result unless integration && provider == "quickbooks"
          return result unless integration.sync_invoices
          return result unless invoice.voided?
          return result if credit_notes_from_void?

          # NOTE: An invoice not in QuickBooks yet is voided by its create, once it records the link.
          external_id = invoice.integration_resources.find_by(integration:, resource_type: :invoice)&.external_id
          return result unless external_id

          throttle!(:quickbooks)
          trigger_action({id: external_id})

          result.external_id = external_id
          result
        rescue LagoHttpClient::HttpError => e
          log_nango_failure(QUICKBOOKS_FAILURE_LOG, e, status: e.error_code)
          raise_if_quickbooks_rate_limited!(e)

          # NOTE: A server error, or a 424 without a ValidationFault (a SystemFault, an action still running),
          #       can pass later: the job retries it.
          fault_messages = quickbooks_fault_messages(e)
          raise if e.error_code.to_i >= 500 || (e.error_code.to_i == 424 && !fault_messages)

          code = fault_messages ? QUICKBOOKS_FAULT_CODE : code(e)
          message = fault_messages&.join(". ").presence || message(e)

          deliver_error_webhook(customer:, code:, message:)
          result.non_retryable_failure!(code:, message:)
        end

        # Sent once the job stops retrying, so the merchant knows to void the QuickBooks invoice by hand.
        def deliver_void_failed_webhook
          deliver_error_webhook(customer:, code: VOID_FAILED, message: "The QuickBooks invoice could not be voided")
        end

        private

        # NOTE: A void with generate_credit_note creates credit notes, the voided remainder included, and they sync as
        #       credit memos. With the QuickBooks invoice also voided, QuickBooks would hold more customer credit than
        #       Lago gives, so that invoice stays open. Credit notes issued before the void do not count.
        def credit_notes_from_void?
          invoice.credit_notes.finalized.where(created_at: invoice.voided_at..).exists?
        end
      end
    end
  end
end
