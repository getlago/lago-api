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
        track_lifetime_alert_activities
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

    # The voided usage leaves the value of the lifetime alerts on its contracts' external ids, read again by their
    # next evaluation. The contract that holds an external id now is the one evaluated.
    def track_lifetime_alert_activities
      after_commit do
        lifetime_external_ids = UsageMonitoring::ContractAlert
          .where(organization_id: invoice.organization_id, window_type: :lifetime, contract_external_id: invoice.contracts.select(:external_id))
          .select(:contract_external_id)

        invoice.organization.contracts.active.where(external_id: lifetime_external_ids).find_each do |contract|
          UsageMonitoring::TrackContractActivityService.call!(contract:)
        end
      end
    end

    # an open provider payment keeps collecting after the void, e.g. a Stripe bank transfer intent
    # still receives the customer's next wire
    def cancel_open_provider_payment
      payment = invoice.open_provider_payment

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
    rescue ::Stripe::StripeError, LagoHttpClient::HttpError, Net::OpenTimeout, Net::ReadTimeout => e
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
      create_voided_credit_note_for_remaining_amount! if invoice.reload.creditable_amount_cents.round.positive?

      requested_credit_note_result
    end

    def requested_credit_note_total_amount_cents
      credit_amount + refund_amount
    end

    def create_requested_credit_note!
      CreditNotes::CreateService.call!(
        invoice:,
        prorate_remaining: true,
        reason: :other,
        description: "Credit note created due to voided invoice #{invoice.id}",
        credit_amount_cents: credit_amount,
        refund_amount_cents: refund_amount,
        items: credit_note_items_matching_requested_amount(invoice:, requested_amount_cents: requested_credit_note_total_amount_cents)
      )
    end

    def create_voided_credit_note_for_remaining_amount!
      remaining_items = remaining_credit_note_items(invoice:)
      estimated_credit_note = estimate_credit_note(invoice:, items: remaining_items)

      credit_note_to_void = CreditNotes::CreateService.call!(
        invoice:,
        prorate_remaining: true,
        reason: :other,
        description: "Credit note created due to voided invoice #{invoice.id}",
        credit_amount_cents: estimated_credit_note.credit_amount_cents,
        items: credit_note_items_attributes(estimated_credit_note)
      )

      CreditNotes::VoidService.call!(credit_note: credit_note_to_void.credit_note)
    end

    def remaining_credit_note_items(invoice:)
      invoice.fees.filter_map do |fee|
        next unless fee.creditable_amount_cents.positive?

        {
          fee_id: fee.id,
          amount_cents: fee.creditable_amount_cents
        }
      end
    end

    def credit_note_items_matching_requested_amount(invoice:, requested_amount_cents:)
      base_items = remaining_credit_note_items(invoice:)
      base_total = estimate_credit_note(invoice:, items: base_items).total_amount_cents.to_f
      return [] if base_total.zero?

      ratio = requested_amount_cents.to_f / base_total

      base_items.map do |item|
        {
          fee_id: item[:fee_id],
          amount_cents: (item[:amount_cents] * ratio)
        }
      end
    end

    def estimate_credit_note(invoice:, items:)
      CreditNotes::EstimateService.call!(invoice:, items:, prorate_remaining: true).credit_note
    end

    def credit_note_items_attributes(credit_note)
      credit_note.items.map do |item|
        {
          fee_id: item.fee_id,
          amount_cents: item.amount_cents
        }
      end
    end
  end
end
