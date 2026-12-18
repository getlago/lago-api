# frozen_string_literal: true

module CreditNotes
  class ProcessDraftsService < BaseService
    Result = BaseResult

    def initialize(invoice:, finalize:)
      @invoice = invoice
      @finalize = finalize
      super
    end

    def call
      # Each partial note rounds against the amounts already booked on earlier notes.
      notes = invoice.credit_notes.draft.order(:sequential_id).lock
      notes = notes.preload(items: {fee: :applied_taxes}) if invoice.contract?
      notes.each do |note|
        refresh_contract_note(note) if invoice.contract?
        next unless finalize

        note.finalized!
        after_commit { publish(note) }
      end
      result
    end

    private

    attr_reader :invoice, :finalize

    def refresh_contract_note(note)
      note.applied_taxes.destroy_all
      adjust_rounding = note.before_tax_wallet? && note.credits_remaining_amount?
      CreditNotes::ComputeTaxesService.call!(credit_note: note, adjust_rounding:)

      total = note.sub_total_excluding_taxes_amount_cents + note.taxes_amount_cents
      # A draft can be refreshed more than once, even after its previous credit rounded to zero.
      if note.refunded? || note.has_offset?
        split_adjustment(note, total)
      else
        note.credit_amount_cents = total
      end
      note.update!(balance_amount_cents: note.credit_amount_cents, total_amount_cents: total)
    end

    def split_adjustment(note, total)
      weights = [note.credit_amount_cents, note.refund_amount_cents, note.offset_amount_cents]
      credit, refund, offset = Integrations::Aggregator::Taxes::Allocation.call(total, weights)
      if note.has_offset? && offset != note.offset_amount_cents
        settlement = note.invoice_settlements.sole
        offset.zero? ? settlement.destroy! : settlement.update!(amount_cents: offset)
      end
      note.assign_attributes(credit_amount_cents: credit, refund_amount_cents: refund, offset_amount_cents: offset)
    end

    def publish(note)
      SegmentTrackJob.perform_later(
        membership_id: CurrentContext.membership,
        event: "credit_note_issued",
        properties: {
          organization_id: note.organization_id,
          credit_note_id: note.id,
          invoice_id: note.invoice_id,
          credit_note_method: "credit"
        }
      )
      SendWebhookJob.perform_later("credit_note.created", note)
      Utils::ActivityLog.produce(note, "credit_note.created")
      CreditNotes::GenerateDocumentsJob.perform_later(note)
    end
  end
end
