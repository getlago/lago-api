# frozen_string_literal: true

module CreditNotes
  class PublishFinalizedDraftService < BaseService
    Result = BaseResult

    def initialize(credit_note:)
      @credit_note = credit_note
      super
    end

    def call
      SegmentTrackJob.perform_later(
        membership_id: CurrentContext.membership,
        event: "credit_note_issued",
        properties: {
          organization_id: credit_note.organization_id,
          credit_note_id: credit_note.id,
          invoice_id: credit_note.invoice_id,
          credit_note_method: "credit"
        }
      )
      SendWebhookJob.perform_later("credit_note.created", credit_note)
      Utils::ActivityLog.produce(credit_note, "credit_note.created")
      CreditNotes::GenerateDocumentsJob.perform_later(credit_note)
      result
    end

    private

    attr_reader :credit_note
  end
end
