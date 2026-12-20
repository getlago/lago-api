# frozen_string_literal: true

module CreditNotes
  class RefreshWalletDraftsService < BaseService
    Result = BaseResult

    def initialize(invoice:, credit_notes: invoice.credit_notes, publish: false)
      @invoice = invoice
      @credit_notes = credit_notes
      @publish = publish
      super
    end

    def call
      # Each partial note must see the credits already booked by earlier notes.
      credit_notes.draft.order(:sequential_id).lock.preload(items: {fee: :applied_taxes}).each do |note|
        next if invoice.tax_pending? && note.items.any?

        note.applied_taxes.destroy_all
        ComputeTaxesService.call!(credit_note: note)
        total = note.sub_total_excluding_taxes_amount_cents + note.taxes_amount_cents
        adjust_amounts(note, total)
        note.assign_attributes(total_amount_cents: total, balance_amount_cents: note.credit_amount_cents)
        if note.items.empty?
          DeleteService.call!(credit_note: note)
          next
        end

        note.status = :finalized if invoice.finalized?
        note.save!
        next unless note.finalized?

        # A deferred tax result bypasses the notifications in RefreshDraftAndFinalizeService.
        after_commit { PublishFinalizedDraftService.call!(credit_note: note) } if publish
        ProviderTaxes::ReportJob.perform_after_commit(credit_note: note) if total.positive? && invoice.provider_taxes?
      end
      result
    end

    private

    attr_reader :invoice, :credit_notes, :publish

    def adjust_amounts(note, total)
      weights = [note.credit_amount_cents, note.refund_amount_cents, note.offset_amount_cents]
      credit, refund, offset = Integrations::Aggregator::Taxes::Allocation.call(total, weights)
      if note.has_offset? && offset != note.offset_amount_cents
        settlement = note.invoice_settlements.sole
        offset.zero? ? settlement.destroy! : settlement.update!(amount_cents: offset)
      end
      note.assign_attributes(credit_amount_cents: credit, refund_amount_cents: refund, offset_amount_cents: offset)
    end
  end
end
