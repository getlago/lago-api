# frozen_string_literal: true

module CreditNotes
  module Refunds
    class WhopService < BaseService
      Result = BaseResult[:credit_note, :refund]

      include Customers::PaymentProviderFinder

      PENDING_STATUSES = %w[pending requires_action].freeze
      FAILED_STATUSES = %w[failed canceled].freeze

      def initialize(credit_note = nil)
        @credit_note = credit_note

        super
      end

      def create
        result.credit_note = credit_note
        return result unless should_process_refund?

        whop_refund = create_whop_refund
        return result.service_failure!(code: "whop_refund_not_found", message: "Whop did not list the refund") unless whop_refund

        refund = Refund.create!(
          organization_id: credit_note.organization_id,
          credit_note:,
          refundable: credit_note,
          reason: :credit_note,
          payment:,
          payment_provider: payment.payment_provider,
          payment_provider_customer: payment_provider_customer(payment),
          amount_cents: ::PaymentProviders::Whop::Client.amount_cents(whop_refund["original_amount"]),
          amount_currency: whop_refund.dig("original_amount", "currency")&.upcase,
          status: whop_refund["status"],
          provider_refund_id: whop_refund["id"]
        )
        apply_status(refund, whop_refund)

        result.refund = refund
        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue LagoHttpClient::HttpError => e
        raise if e.error_code.to_i >= 500 || [409, 429].include?(e.error_code.to_i)

        handle_refund_failure(message: e.error_body, code: e.error_code)
        result
      end

      # A refund Whop reports before its create recorded it is tried again once the create has.
      def update_status(payment_provider:, whop_refund:)
        refund = Refund.find_by(provider_refund_id: whop_refund["id"], payment_provider_id: payment_provider.id)
        return result.not_found_failure!(resource: "whop_refund") if !refund && whop_refund.dig("metadata", "lago_credit_note_id")
        return result unless refund

        result.refund = refund
        @credit_note = result.credit_note = refund.credit_note
        @payment = refund.payment
        return result if credit_note.succeeded? || refund.status == whop_refund["status"]

        refund.update!(status: whop_refund["status"])
        apply_status(refund, whop_refund)
        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      end

      private

      attr_accessor :credit_note

      delegate :organization, :invoice, to: :credit_note

      def should_process_refund?
        return false if !credit_note.refunded? || credit_note.succeeded? || invoice.payment_dispute_lost_at?

        payment.present?
      end

      def payment
        return @payment if defined?(@payment)

        @payment = invoice.refundable_payment
      end

      def client
        @client ||= ::PaymentProviders::Whop::Client.new(payment.payment_provider)
      end

      # Whop answers a retried request with the refund it already made, and the response is the payment: the refund is
      # found on it by the credit note it carries.
      def create_whop_refund
        whop_payment = client.retrieve_payment(payment.provider_payment_id)
        client.refund_payment(
          payment.provider_payment_id,
          {
            partial_amount: partial_amount(whop_payment),
            metadata: {
              lago_credit_note_id: credit_note.id,
              lago_invoice_id: invoice.id,
              lago_payment_provider_id: payment.payment_provider_id
            }
          },
          idempotency_key: "refund-#{credit_note.id}"
        )
        client.list_refunds(payment_id: payment.provider_payment_id)
          .find { |whop_refund| whop_refund.dig("metadata", "lago_credit_note_id") == credit_note.id }
      end

      # Whop takes the amount in the payment's settlement currency and refunds the buyer at the payment's own rate. It is
      # derived from totals a refund never changes, so a retry sends the same request; an amount covering what is left
      # refunds the rest.
      def partial_amount(whop_payment)
        settled = ::PaymentProviders::Whop::Client.amount_cents(whop_payment["total"])
        presented = ::PaymentProviders::Whop::Client.amount_cents(whop_payment["presentment_total"])

        Money.from_cents((credit_note.refund_amount_cents * settled.to_r / presented).round, whop_payment["currency"].upcase).to_f
      end

      def apply_status(refund, whop_refund)
        if FAILED_STATUSES.include?(refund.status)
          handle_refund_failure(message: whop_refund["failure_message"] || "Payment refund failed", code: whop_refund["failure_reason"])
        else
          update_credit_note_status(PENDING_STATUSES.include?(refund.status) ? :pending : refund.status)
        end
        Utils::SegmentTrack.refund_status_changed(refund.status, credit_note.id, organization.id)
      end

      def handle_refund_failure(message:, code:)
        SendWebhookJob.perform_later(
          "credit_note.refund_failure",
          credit_note,
          provider_customer_id: payment_provider_customer(payment)&.provider_customer_id,
          provider_error: {message:, error_code: code}
        )
        update_credit_note_status(:failed)
        Utils::ActivityLog.produce(credit_note, "credit_note.refund_failure")
      end

      def update_credit_note_status(status)
        credit_note.refund_status = status
        credit_note.refunded_at = Time.current if credit_note.succeeded?
        credit_note.save!
      end
    end
  end
end
