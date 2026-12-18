# frozen_string_literal: true

module CreditNotes
  class EstimateService < BaseService
    include ItemBuilder

    Result = BaseResult[:credit_note]

    def initialize(invoice:, items:, invoice_void: false)
      @invoice = invoice
      @items_attr = items
      @invoice_void = invoice_void

      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice
      return result.forbidden_failure! unless License.premium?
      return result.forbidden_failure! if product_fee_feature_unavailable?
      return result.not_allowed_failure!(code: "invalid_type_or_status") unless valid_type_or_status?

      @credit_note = CreditNote.new(
        organization_id: invoice.organization_id,
        customer: invoice.customer,
        invoice:,
        invoice_void: @invoice_void,
        total_amount_currency: invoice.currency,
        credit_amount_currency: invoice.currency,
        refund_amount_currency: invoice.currency,
        balance_amount_currency: invoice.currency
      )

      build_items
      return result unless result.success?

      compute_amounts_and_taxes
      return result unless result.success?

      adjust_amounts_with_rounding unless credit_note.cumulative_rounding?

      result.credit_note = credit_note
      result
    end

    private

    attr_reader :invoice, :items_attr, :credit_note

    def valid_type_or_status?
      return false if invoice.status.in?(%w[pending failed])
      return false if invoice.credit_purchase?
      return false if invoice.credit? && (invoice.payment_status != "succeeded" || invoice.associated_active_wallet.nil?)

      invoice.version_number >= Invoice::CREDIT_NOTES_MIN_VERSION
    end

    def compute_amounts_and_taxes
      taxes_result = CreditNotes::ComputeTaxesService.call(credit_note:, adjust_rounding: credit_note.credits_remaining_amount?(estimate: true))
      return result.fail_with_error!(taxes_result.error) unless taxes_result.success?

      credit_note.credit_amount_cents = compute_creditable_amount
      compute_refundable_amount

      credit_note.credit_amount_cents = 0 if invoice.credit?
      credit_note.total_amount_cents = credit_note.credit_amount_cents
    end

    def compute_creditable_amount
      return credit_note.sub_total_including_taxes_amount_cents if credit_note.cumulative_rounding?

      (
        credit_note.items.sum(&:amount_cents) -
        credit_note.precise_adjustment_amount_cents +
        credit_note.precise_taxes_amount_cents
      ).round
    end

    def compute_refundable_amount
      credit_note.refund_amount_cents = credit_note.credit_amount_cents

      refundable_amount_cents = invoice.refundable_amount_cents
      return unless credit_note.credit_amount_cents > refundable_amount_cents

      credit_note.refund_amount_cents = refundable_amount_cents
    end

    # NOTE: The goal of this method is to adjust the amounts so
    #       that sub total exluding taxes + taxes amount = total amount
    #       taking the rounding into account
    def adjust_amounts_with_rounding
      subtotal = credit_note.total_amount_cents - credit_note.taxes_amount_cents

      if subtotal != credit_note.sub_total_excluding_taxes_amount_cents
        if subtotal > credit_note.sub_total_excluding_taxes_amount_cents
          credit_note.total_amount_cents -= 1
        elsif credit_note.taxes_amount_cents > 0
          credit_note.taxes_amount_cents -= 1
        end

        credit_note.credit_amount_cents = credit_note.total_amount_cents
        credit_note.balance_amount_cents = credit_note.credit_amount_cents
      end
    end
  end
end
