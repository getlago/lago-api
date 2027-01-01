# frozen_string_literal: true

module Invoices
  module Payments
    class WhopService < BaseService
      include Customers::PaymentProviderFinder
      include TypedResults

      PROVIDER_NAME = "Whop"

      RESULTS = {
        update_payment_status: BaseResult[:payment, :invoice],
        generate_payment_url: BaseResult[:payment_url, :provider_session_id],
        expire_payment_url: BaseResult
      }.freeze

      private

      attr_accessor :invoice

      delegate :organization, :customer, to: :invoice

      # A checkout link payment has no Lago payment until Whop collects it.
      def update_payment_status(payment_provider:, payment:, whop_payment_id:, status:, amount_cents:, currency:, metadata:, voidable: false)
        return record_checkout_payment(payment_provider, whop_payment_id, status:, amount_cents:, currency:, metadata:) unless payment

        @invoice = payment.payable
        result.payment = payment
        result.invoice = invoice

        payable_payment_status = payment_provider.determine_payment_status(status).to_s
        updated = ::PaymentProviders::Whop::Payments::ApplyStatusService.call!(
          payment:, whop_payment_id:, status:, payable_payment_status:, voidable:
        ).updated
        return result unless updated
        unless invoice_payable?
          # A charge Lago had failed can still be collected after the invoice was settled another way.
          deliver_mismatch("duplicate_payment", whop_payment_id, payment.amount_cents, payment.amount_currency) if payable_payment_status == "succeeded"
          return result
        end

        deliver_success(payment) if payable_payment_status == "succeeded"
        update_invoice_payment_status(payable_payment_status)

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      end

      def generate_payment_url(invoice, payment_intent)
        @invoice = invoice

        link = ::PaymentProviders::Whop::Payments::CreateCheckoutLinkService.call!(
          payment_provider: payment_provider(customer),
          payable: invoice,
          amount_cents: invoice.total_due_amount_cents,
          title: "#{invoice.billing_entity.name} - Invoice #{invoice.number}"
        )
        result.payment_url = link.payment_url
        result.provider_session_id = link.checkout_configuration_id
        delete_previous_links(payment_intent)
        result
      rescue LagoHttpClient::HttpError => e
        result.third_party_failure!(third_party: PROVIDER_NAME, error_code: e.error_code, error_message: e.error_body)
      end

      # Whop keeps a checkout link usable until it is deleted.
      def expire_payment_url(invoice, payment_intent)
        @invoice = invoice
        return result if payment_intent.provider_session_id.blank?

        ::PaymentProviders::Whop::Client.new(payment_provider(customer)).delete_checkout_configuration(payment_intent.provider_session_id)
        result
      rescue LagoHttpClient::HttpError => e
        raise unless e.error_code.to_i == 404

        result
      end

      # Lago replaces a payment link a day after making it. Whop keeps every link payable until it is deleted.
      def delete_previous_links(payment_intent)
        client = ::PaymentProviders::Whop::Client.new(payment_provider(customer))

        PaymentIntent.expired.where(invoice:).where.not(id: payment_intent&.id).where.not(provider_session_id: nil).find_each do |previous|
          client.delete_checkout_configuration(previous.provider_session_id)
          previous.update!(provider_session_id: nil)
        rescue LagoHttpClient::HttpError => e
          previous.update!(provider_session_id: nil) if e.error_code.to_i == 404
        end
      end

      def record_checkout_payment(payment_provider, whop_payment_id, status:, amount_cents:, currency:, metadata:)
        return result unless payment_provider.determine_payment_status(status) == :succeeded

        @invoice = Invoice.find_by(id: metadata["lago_payable_id"], organization_id: payment_provider.organization_id)
        return result unless invoice
        return deliver_mismatch("currency_mismatch", whop_payment_id, amount_cents, currency) unless currency.casecmp?(invoice.currency)

        settled = !invoice_payable?
        amount_owed = settled ? 0 : invoice.total_due_amount_cents
        return deliver_mismatch("amount_mismatch", whop_payment_id, amount_cents, currency) if amount_cents.to_i < amount_owed

        # Money Whop collected is always recorded, even on an invoice settled another way meanwhile, so it can be
        # refunded: the invoice is left as it is and the merchant is told.
        payment = ApplicationRecord.transaction do
          invoice.update!(payment_attempts: invoice.payment_attempts + 1) unless settled

          Payment.new(
            organization_id: invoice.organization_id,
            payable: invoice,
            customer:,
            payment_provider_id: payment_provider.id,
            payment_provider_customer_id: customer.whop_customer&.id,
            amount_cents: settled ? amount_cents : amount_owed,
            amount_currency: invoice.currency,
            status: "pending"
          ).tap do |new_payment|
            ::PaymentProviders::Whop::Payments::ApplyStatusService.call!(
              payment: new_payment, whop_payment_id:, status:, payable_payment_status: "succeeded"
            )
          end
        end

        result.payment = payment
        result.invoice = invoice
        return deliver_mismatch("duplicate_payment", whop_payment_id, amount_cents, currency) if settled

        deliver_mismatch("overpayment", whop_payment_id, amount_cents, currency) if amount_cents > amount_owed
        deliver_success(payment)
        update_invoice_payment_status("succeeded")

        result
      rescue ActiveRecord::RecordNotUnique => e
        raise unless violated_unique_index(e) == "index_payments_on_provider_payment_id_and_payment_provider_id"

        result.payment = Payment.find_by(provider_payment_id: whop_payment_id, payment_provider_id: payment_provider.id)
        result
      end

      def deliver_success(payment)
        SendWebhookJob.perform_later("payment.succeeded", payment)
        PaymentReceipts::CreateJob.perform_later(payment) if organization.issue_receipts_enabled?
        Integrations::Aggregator::Payments::CreateJob.perform_later(payment:) if payment.should_sync_payment?
      end

      def invoice_payable?
        !(invoice.payment_succeeded? || invoice.voided? || invoice.closed?)
      end

      def update_invoice_payment_status(payable_payment_status)
        params = {
          payment_status: (payable_payment_status == "processing") ? :pending : payable_payment_status,
          ready_for_payment_processing: %w[pending failed].include?(payable_payment_status)
        }

        if payable_payment_status == "succeeded"
          params[:total_paid_amount_cents] = invoice.payments.where(payable_payment_status: :succeeded).sum(:amount_cents)
        end

        Invoices::UpdateService.call!(
          invoice:, params:, provider_update: true, payment_refused: result.payment.provider_refused?, webhook_notification: true
        )
      end

      def deliver_mismatch(error_code, whop_payment_id, amount_cents, currency)
        DeliverErrorWebhookService.call_async(invoice, {
          provider_customer_id: customer.whop_customer&.provider_customer_id,
          provider_error: {
            message: "Whop payment #{whop_payment_id} collected #{Money.from_cents(amount_cents.to_i, currency)} #{currency} for the invoice",
            error_code:
          }
        })
        result
      end
    end
  end
end
