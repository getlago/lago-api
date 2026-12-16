# frozen_string_literal: true

module Invoices
  class RefreshDraftAndFinalizeService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") if invoice.nil?
      return result.forbidden_failure! unless invoice.subscription? || invoice.contract?

      invoice.with_lock do
        result.invoice = invoice
        return result unless invoice.draft?
        return result.forbidden_failure!(code: "cannot_finalize_with_pending_taxes") if invoice.tax_pending?
        drafted_issuing_date = invoice.issuing_date

        invoice.issuing_date = invoice.issuing_date_on_finalization if invoice.subscription?
        refresh_result = Invoices::RefreshDraftService.call(invoice:, context: :finalize)
        if invoice.tax_pending?
          # Keep the draft date until taxes are resolved.
          invoice.update!(issuing_date: drafted_issuing_date) if invoice.subscription?
          # rubocop:disable Rails/TransactionExitStatement
          return refresh_result
          # rubocop:enable Rails/TransactionExitStatement
        end
        refresh_result.raise_if_error!

        # A contract fee refresh can cross midnight in the customer's timezone.
        invoice.issuing_date = invoice.issuing_date_on_finalization if invoice.contract?
        invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)
        Invoices::TransitionToFinalStatusService.call(invoice:)
        invoice.save!

        invoice.credit_notes.each(&:finalized!)
      end

      result.invoice = invoice.reload
      after_commit do
        clear_invoice_generation_errors(invoice)
        unless invoice.closed?
          SendWebhookJob.perform_later("invoice.created", invoice)
          Utils::ActivityLog.produce(invoice, "invoice.created")
          GenerateDocumentsJob.perform_later(invoice:, notify: should_deliver_email?)
          Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:) if invoice.should_sync_invoice?
          Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_later(invoice:) if invoice.should_sync_hubspot_invoice?
          Invoices::Payments::CreateService.call_async(invoice:)
        end

        invoice.credit_notes.each do |credit_note|
          track_credit_note_created(credit_note)
          SendWebhookJob.perform_later("credit_note.created", credit_note)
          Utils::ActivityLog.produce(credit_note, "credit_note.created")
          CreditNotes::GenerateDocumentsJob.perform_later(credit_note)
        end

        # In a job: before the commit its contract lock would follow the wallet payment's locks, and a failure here
        # would fail a finalization that already committed.
        RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob.perform_later(invoice) if invoice.contract?
      end

      result
    end

    private

    attr_accessor :invoice, :result

    def track_credit_note_created(credit_note)
      SegmentTrackJob.perform_later(
        membership_id: CurrentContext.membership,
        event: "credit_note_issued",
        properties: {
          organization_id: credit_note.organization.id,
          credit_note_id: credit_note.id,
          invoice_id: credit_note.invoice_id,
          credit_note_method: "credit"
        }
      )
    end

    def should_deliver_email?
      License.premium? &&
        invoice.billing_entity.email_settings.include?("invoice.finalized")
    end

    def clear_invoice_generation_errors(invoice)
      invoice_error = invoice.error_details.invoice_generation_error.last
      return if invoice_error.blank?

      delete_generating_sequence_number_error(invoice_error)
    end

    def delete_generating_sequence_number_error(invoice_error)
      backtrace = invoice_error.details["backtrace"]&.first || ""
      return unless backtrace.include?("generate_organization_sequential_id") || backtrace.include?("generate_billing_entity_sequential_id")

      invoice_error.delete
    end
  end
end
