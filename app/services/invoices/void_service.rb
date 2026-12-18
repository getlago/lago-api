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
      return if invoice.creditable_amount_cents.round.zero?

      items = remaining_credit_note_items
      estimate = CreditNotes::EstimateService.call!(invoice:, items:).credit_note
      requested = credit_amount + refund_amount
      if requested.positive?
        outstanding = invoice.sub_total_including_taxes_amount_cents - invoice.credit_notes.sum(:total_amount_cents)
        net, tax = Integrations::Aggregator::Taxes::Allocation.call(requested, [estimate.sub_total_excluding_taxes_amount_cents, estimate.taxes_amount_cents])
        credit_items, items = split_credit_note_items(items, estimate, net, full_credit: requested == outstanding)
        credit_taxes, taxes = split_taxes(estimate, tax)
        create_credit_note!(items: credit_items, taxes: credit_taxes, credit: credit_amount, refund: refund_amount)
        invoice.reload
        # A fee can be exhausted while a cent of VAT is still outstanding.
        return if requested >= outstanding || requested >= estimate.total_amount_cents
      end

      remainder = create_credit_note!(items:, taxes:, credit: estimate.total_amount_cents - requested)
      CreditNotes::VoidService.call!(credit_note: remainder)
    end

    def create_credit_note!(items:, taxes:, credit:, refund: 0)
      CreditNotes::CreateService.call!(
        invoice:,
        reason: :other,
        description: "Credit note created due to voided invoice #{invoice.id}",
        credit_amount_cents: credit,
        refund_amount_cents: refund,
        allocated_taxes: taxes,
        items:
      ).credit_note
    end

    def remaining_credit_note_items
      invoice.fees.sort_by { |fee| [fee.created_at, fee.id] }.filter_map do |fee|
        amount = fee.creditable_amount_cents
        {fee_id: fee.id, amount_cents: amount} if amount.positive?
      end
    end

    # Allocate each tax once so ties on the two notes cannot both go to the same rate.
    def split_taxes(estimate, tax)
      rows = estimate.applied_taxes
      amounts = Integrations::Aggregator::Taxes::Allocation.call(tax, rows.map(&:amount_cents))
      credit = {}
      remainder = {}
      rows.each_with_index do |row, index|
        key = [row.tax_code, row.tax_rate]
        credit[key] = amounts[index]
        remainder[key] = row.amount_cents - amounts[index]
      end
      [credit, remainder]
    end

    def split_credit_note_items(items, estimate, net, full_credit:)
      total = estimate.sub_total_excluding_taxes_amount_cents
      return [[], items] if total.zero?

      weights = items.pluck(:amount_cents)
      gross = weights.sum.to_d * net / total
      # Legacy notes could book a cent without consuming it on any fee.
      if full_credit && invoice.progressive_billing_credit_amount_cents.zero? && estimate.precise_coupons_adjustment_amount_cents.zero?
        gross = weights.sum
      end
      amounts = Integrations::Aggregator::Taxes::Allocation.call(gross, weights)

      items.zip(amounts).map do |item, amount|
        base = item.fetch(:amount_cents)
        share = (base.to_d * net / total).round(CreditNote::DB_PRECISION_SCALE)
        [item.merge(amount_cents: share, allocated_amount_cents: amount),
          item.merge(amount_cents: base - share, allocated_amount_cents: base - amount)]
      end.transpose
    end
  end
end
