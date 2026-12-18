# frozen_string_literal: true

module Invoices
  class VoidService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:, params: {})
      @invoice = invoice
      @params = params
      @generate_credit_note = ActiveModel::Type::Boolean.new.cast(params[:generate_credit_note])
      @refund_amount = params[:refund_amount].to_i
      @credit_amount = params[:credit_amount].to_i
      super
    end

    activity_loggable(
      action: "invoice.voided",
      record: -> { invoice }
    )

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice
      return result.forbidden_failure! unless generate_credit_note_allowed?
      unless valid_credit_note_amounts?
        return result.single_validation_failure!(
          field: :credit_refund_amount,
          error_code: "total_amount_exceeds_invoice_amount"
        )
      end

      if (expiry_error = expire_top_up_payment_links)
        return result.service_failure!(code: "payment_link_expiration_failed", message: expiry_error)
      end

      invoice.with_lock do
        return result.not_allowed_failure!(code: "not_voidable") if invoice.voided?

        invoice.void!
        flag_lifetime_usage_for_refresh
        cancel_open_provider_payment
        fail_pending_top_ups

        invoice.credits.each do |credit|
          AppliedCoupons::RecreditService.call!(credit:) if credit.applied_coupon_id.present?
        end

        # when generate_credit_note, we count the wallet value on the creditable value
        # so we don't need to recredit the wallet
        if generate_credit_note
          create_credit_notes!
        else
          invoice.wallet_transactions.outbound.each do |wallet_transaction|
            WalletTransactions::RecreditService.call!(wallet_transaction:) if wallet_transaction.wallet.active?
          end
        end
      end

      unless invoice.voided?
        return result.service_failure!(code: "void_operation_failed", message: "Failed to void the invoice")
      end

      result.invoice = invoice
      SendWebhookJob.perform_later("invoice.voided", result.invoice)
      Invoices::ProviderTaxes::VoidJob.perform_later(invoice:)
      Integrations::Aggregator::Invoices::Hubspot::UpdateJob.perform_later(invoice:) if invoice.should_update_hubspot_invoice?
      Integrations::Aggregator::Invoices::VoidJob.perform_later(invoice:) if void_quickbooks_invoice?

      result
    rescue AASM::InvalidTransition => _e
      result.not_allowed_failure!(code: "not_voidable")
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :invoice, :params, :generate_credit_note, :credit_amount, :refund_amount

    def generate_credit_note_allowed?
      return true unless generate_credit_note
      License.premium?
    end

    # Integrations::Aggregator::Invoices::VoidService decides whether the QuickBooks invoice is voided.
    def void_quickbooks_invoice?
      invoice.integration_resources.joins(:integration)
        .exists?(resource_type: :invoice, integrations: {type: "Integrations::QuickbooksIntegration"})
    end

    def flag_lifetime_usage_for_refresh
      LifetimeUsages::FlagRefreshFromInvoiceService.call(invoice:).raise_if_error!
    end

    # an open provider payment keeps collecting after the void, e.g. a Stripe bank transfer intent
    # still receives the customer's next wire
    def cancel_open_provider_payment
      payment = invoice.payments.where(payable_payment_status: %w[pending processing]).first

      if payment
        PaymentProviders::CancelPaymentJob.perform_after_commit(payment)
      end
    end

    # A payment link opened before the void could still pay the invoice, and settle the top-up failed
    # below. Expired first, outside the lock since it calls the provider.
    # Returns an error message when the provider cannot be reached: the void then fails, and can be retried.
    def expire_top_up_payment_links
      return unless invoice.credit? && invoice.finalized?

      PaymentIntents::ExpireService.call!(invoice:)
      nil
    rescue NotImplementedError, ArgumentError => e
      # ArgumentError: the customer's new provider cannot expire links (not declared in its RESULTS)
      raise if e.is_a?(ArgumentError) && !e.message.include?("is not declared in RESULTS")

      # The customer's provider was removed or changed, so it cannot expire the link, and Lago no
      # longer receives that provider's payments: the link is expired on Lago's side only
      PaymentIntent.active.where(invoice:).find_each do |payment_intent|
        payment_intent.update!(status: :expired, expires_at: Time.current)
      end
      nil
    rescue ::Stripe::StripeError => e
      e.message
    end

    # A voided top-up invoice will never be paid, so its pending top-up must fail.
    # Left pending, it keeps counting in the wallet's threshold check and blocks the auto top-up.
    # Found through the credit fee, as Invoices::PrepaidCreditJob does.
    # A payment still processing (a SEPA or ACH debit) cannot be cancelled: the top-up stays pending
    # and the provider's webhook settles or fails it, so the wallet cannot be topped up twice.
    def fail_pending_top_ups
      return unless invoice.credit?
      return if invoice.payments.where(payable_payment_status: :processing).exists?

      invoice.fees.where(fee_type: :credit).includes(:invoiceable).find_each do |fee|
        wallet_transaction = fee.invoiceable
        next unless wallet_transaction.is_a?(WalletTransaction)
        next unless wallet_transaction.inbound? && wallet_transaction.pending?

        WalletTransactions::MarkAsFailedService.call!(wallet_transaction:)
      end
    end

    def valid_credit_note_amounts?
      return true unless generate_credit_note

      return false if credit_amount > invoice.creditable_amount_cents
      return false if refund_amount > invoice.refundable_amount_cents
      return false if (credit_amount + refund_amount) > invoice.creditable_amount_cents

      true
    end

    def create_credit_notes!
      requested_credit_note_result = create_requested_credit_note! if requested_credit_note_total_amount_cents.positive?
      invoice.reload
      create_voided_credit_note_for_remaining_amount! if credit_remaining?

      requested_credit_note_result
    end

    def credit_remaining?
      return invoice.creditable_amount_cents.round.positive? unless invoice.prepaid_credit_before_tax_amount_cents.positive?

      # Several fees can still owe a fraction even when each has exhausted its whole cents.
      invoice.sub_total_including_taxes_amount_cents > invoice.credit_notes.sum(:total_amount_cents)
    end

    def requested_credit_note_total_amount_cents
      credit_amount + refund_amount
    end

    def create_requested_credit_note!
      CreditNotes::CreateService.call!(
        invoice:,
        reason: :other,
        description: "Credit note created due to voided invoice #{invoice.id}",
        credit_amount_cents: credit_amount,
        refund_amount_cents: refund_amount,
        context: :invoice_void,
        items: credit_note_items_matching_requested_amount(invoice:, requested_amount_cents: requested_credit_note_total_amount_cents)
      )
    end

    def create_voided_credit_note_for_remaining_amount!
      remaining_items = remaining_credit_note_items(invoice:)
      estimated_credit_note = estimate_credit_note(invoice:, items: remaining_items)

      credit_note_to_void = CreditNotes::CreateService.call!(
        invoice:,
        reason: :other,
        description: "Credit note created due to voided invoice #{invoice.id}",
        credit_amount_cents: estimated_credit_note.credit_amount_cents,
        items: remaining_items
      )

      CreditNotes::VoidService.call!(credit_note: credit_note_to_void.credit_note)
    end

    def remaining_credit_note_items(invoice:)
      if invoice.prepaid_credit_before_tax_amount_cents.positive?
        credited = CreditNoteItem.where(organization_id: invoice.organization_id, credit_note_id: invoice.credit_notes.select(:id))
          .group(:fee_id).sum(:precise_amount_cents)
      end

      fees = invoice.fees
      fees = fees.sort_by { |fee| [fee.created_at, fee.id] } if credited
      fees.filter_map do |fee|
        amount = fee.creditable_amount_cents
        if credited
          # Subtract each share at its own precision. Rounding the remainder again
          # would count a half cent twice or lose it at the fee's credit limit.
          remaining = fee.amount_cents - credited.fetch(fee.id, 0.to_d)
          next unless remaining.positive?

          amount = CreditNotes::ItemAmount.new(amount, remaining)
        else
          next unless amount.positive?
        end

        {fee_id: fee.id, amount_cents: amount}
      end
    end

    def credit_note_items_matching_requested_amount(invoice:, requested_amount_cents:)
      base_items = remaining_credit_note_items(invoice:)
      base_total = estimate_credit_note(invoice:, items: base_items).total_amount_cents
      return [] if base_total.zero?

      running = 0.to_d
      base_items.map do |item|
        base = item[:amount_cents]
        if base.is_a?(CreditNotes::ItemAmount)
          # Round the cumulative gross once per line, so two 12.5-cent shares book 25 cents.
          precise = (base.precise_cents * requested_amount_cents / base_total).round(CreditNote::DB_PRECISION_SCALE)
          cents = (running + precise).round - running.round
          running += precise
          amount = CreditNotes::ItemAmount.new(cents, precise)
        else
          amount = base.to_d * requested_amount_cents / base_total
        end

        {fee_id: item[:fee_id], amount_cents: amount}
      end
    end

    def estimate_credit_note(invoice:, items:)
      CreditNotes::EstimateService.call!(invoice:, items:).credit_note
    end
  end
end
