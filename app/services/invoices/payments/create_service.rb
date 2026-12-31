# frozen_string_literal: true

module Invoices
  module Payments
    class CreateService < BaseService
      Result = BaseResult[:invoice, :payment, :payment_provider]

      include Customers::PaymentProviderFinder

      # Delay the first auto-payment for hosted-checkout customers so their manual payment settles first.
      CHECKOUT_AUTO_PAYMENT_DELAY = ENV.fetch("LAGO_CHECKOUT_AUTO_PAYMENT_DELAY_SECONDS", 10.minutes.to_i).to_i.seconds

      def initialize(invoice:, payment_provider: nil, payment_method_params: {})
        @invoice = invoice
        @provider = payment_provider&.to_sym
        @payment_method_params = payment_method_params

        super
      end

      def call
        result.invoice = invoice
        return result unless should_process_payment?

        unless invoice.total_amount_cents.positive?
          update_invoice_payment_status(payment_status: :succeeded)
          return result
        end

        if processing_payment
          # Payment is being processed, return the existing payment
          # Status will be updated via webhooks
          result.payment = processing_payment
          return result
        end

        # No new charge until the reactivation, even for a job queued before the deactivation. The payments already
        # made are still recorded, by the webhooks of the provider.
        return result if invoice.organization.billing_paused?

        invoice.update!(payment_attempts: invoice.payment_attempts + 1)

        payment = Payment.find_or_initialize_by(payable: invoice, payable_payment_status: "pending")
        payment.status = "pending" if payment.new_record?

        # A reused pending payment takes the current provider customer: the stored one may have been
        # discarded, or the customer may have moved to another provider.
        payment.assign_attributes(
          organization_id: invoice.organization_id,
          customer_id: invoice.customer_id,
          payment_provider: current_payment_provider,
          payment_provider_customer: current_payment_provider_customer,
          payment_method_id: determine_payment_method&.id
        )
        # Providers keep the answer of the idempotency key `payment-<id>` for a while, and refuse the same
        # key with another amount, so the amount only follows the invoice on a new provider customer.
        if payment.new_record? || payment.payment_provider_customer_id_changed?
          payment.assign_attributes(amount_cents: invoice.total_due_amount_cents, amount_currency: invoice.currency)
        end
        payment.save!

        result.payment = payment

        payment_result = create_provider_payment(payment)
        return result unless payment_result

        payment_status = payment_result.payment.payable_payment_status
        record_charge_status(payment_status:, payment_refused: payment.provider_refused?)

        Integrations::Aggregator::Payments::CreateJob.perform_later(payment:) if result.payment.should_sync_payment?

        result
      end

      def call_async
        return result unless provider

        forced_delay = nil
        forced_delay = CHECKOUT_AUTO_PAYMENT_DELAY if defer_for_checkout_organization?

        AfterCommitEverywhere.after_commit do
          Invoices::Payments::CreateJob
            .set(wait: forced_delay)
            .perform_later(invoice:, payment_provider: provider, payment_method_params:)
        end

        result.payment_provider = provider
        result
      end

      private

      attr_reader :invoice, :payment, :payment_method_params

      delegate :customer, to: :invoice

      def provider
        @provider ||= invoice.customer.payment_provider&.to_sym
      end

      # Delay the first auto-payment for orgs using hosted checkout so it can't race a manual checkout
      # and double-charge; skip flows that pay synchronously (gated subs, auto wallet top-ups, credit purchases).
      def defer_for_checkout_organization?
        return false unless invoice.payment_attempts.zero?
        return false if invoice.credit_purchase?
        return false if (invoice.credit? || invoice.one_off?) && skip_credit_invoice_delay?
        return false if invoice.subscription? && invoice.subscription_payment_gated?
        return false if non_manual_wallet_topup?
        return false if determine_payment_method&.shared_payment_token?

        PaymentIntent.where(organization_id: invoice.organization_id).exists?
      end

      def skip_credit_invoice_delay?
        invoice.organization.feature_flag_enabled?(:skip_credit_invoice_auto_payment_delay)
      end

      def non_manual_wallet_topup?
        invoice.credit? && invoice.wallet_transactions.inbound.where.not(source: :manual).exists?
      end

      def should_process_payment?
        return false if invoice.self_billed?
        return false if invoice.payment_succeeded? || invoice.voided? || invoice.closed?
        return false if current_payment_provider.blank?
        return false if stripe_shared_payment_token_only? && !determine_payment_method&.shared_payment_token?

        current_payment_provider_customer&.provider_customer_id &&
          (determine_payment_method.present? ||
            provider_payment_method_pending_backfill? ||
            stripe_customer_balance_only?)
      end

      # NOTE: A Stripe customer_balance (V-BAN) customer has no instrument to pull from, so no
      #       PaymentMethod record ever exists for it. Such customers are still chargeable: the
      #       attempt opens an awaiting-funds PaymentIntent for the wire to land on, which is what
      #       makes the payment reconcilable. Scoped to customer_balance rather than every
      #       setup-less method because it is the only one the Stripe payment payload builder
      #       supports off-session; crypto would be attempted with no payment method and fail.
      #       Guarded on the class since provider_payment_methods is Stripe-specific.
      def stripe_customer_balance_only?
        current_payment_provider_customer.is_a?(PaymentProviderCustomers::StripeCustomer) &&
          current_payment_provider_customer.provider_payment_methods == ["customer_balance"]
      end

      def stripe_shared_payment_token_only?
        current_payment_provider_customer.is_a?(PaymentProviderCustomers::StripeCustomer) &&
          current_payment_provider_customer.shared_payment_token_only?
      end

      # NOTE: While the OSS payment methods backfill is still running
      #       (rake migrations:backfill_*_payment_methods), a provider customer can have a
      #       provider-side payment method/mandate with no matching PaymentMethod record yet.
      #       In that window determine_payment_method is nil, but the payment can still be
      #       processed since the provider service falls back to the provider-side method.
      def provider_payment_method_pending_backfill?
        legacy_id = current_payment_provider_customer&.legacy_provider_method_id
        legacy_id.present? &&
          current_payment_provider_customer.payment_methods.with_discarded.where(provider_method_id: legacy_id).none?
      end

      # Returns nil when the provider call ended the attempt (already paid, or a payment failure).
      def create_provider_payment(payment)
        ::PaymentProviders::CreatePaymentFactory.new_instance(
          provider: current_provider_type,
          payment:,
          reference: payment_reference,
          metadata: {
            lago_invoice_id: invoice.id,
            lago_customer_id: invoice.customer_id,
            invoice_issuing_date: invoice.issuing_date.iso8601,
            invoice_type: invoice.invoice_type
          }
        ).call!
      rescue Invoices::Payments::AlreadyPaidError
        drop_unused_pending_payment
        nil
      rescue BaseService::ServiceFailure => e
        handle_payment_failure(e)
        nil
      end

      # NOTE: The invoice was settled by another payment so we can drop the unused pending payment.
      #
      # Reload from the DB before destroying: a concurrent attempt shares this same row (only one
      # pending/processing provider payment exists per payable) and may have already advanced it by
      # setting a provider_payment_id or marking it succeeded. `result.payment` here is a stale
      # in-memory copy, so relying on it can destroy a payment that maps to a real provider charge
      # and orphan the PaymentReceipts::CreateJob already enqueued for it.
      def drop_unused_pending_payment
        persisted_payment = Payment.find_by(id: result.payment.id)
        if persisted_payment && persisted_payment.provider_payment_id.nil? && persisted_payment.payable_payment_status != "succeeded"
          persisted_payment.destroy
        end
        result.payment = nil
      end

      def handle_payment_failure(failure)
        result.payment = failure.result.payment

        deliver_error_webhook(failure) unless skip_error_webhook?(failure)

        # Stripe returns declines as card errors. A failed provider request can also mean invalid credentials.
        record_charge_status(
          payment_status: invoice_payment_status_after(failure),
          payment_refused: failure.original_error.is_a?(::Stripe::CardError)
        )

        raise RetriableError if failure.result.should_retry

        # Some errors should be investigated and need to be raised
        raise failure if failure.result.reraise
      end

      def current_payment_provider
        @current_payment_provider ||= payment_provider(customer)
      end

      # Unlike `provider`, which can be the type named by the job when it was enqueued, this is the type
      # of the provider the payment is charged through.
      def current_provider_type
        current_payment_provider.payment_type.to_sym
      end

      def current_payment_provider_customer
        @current_payment_provider_customer ||= customer.payment_provider_customers
          .find_by(payment_provider_id: current_payment_provider.id)
      end

      # A retried failure leaves the invoice awaiting payment. Recording it as
      # failed would be terminal for a payment-gated subscription, which cancels
      # before the retry can offer the customer an authentication challenge.
      def invoice_payment_status_after(failure)
        if failure.result.should_retry
          :pending
        else
          failure.result.payment.payable_payment_status
        end
      end

      # The invoice can be paid another way while the provider is answering: only a success may follow that.
      def record_charge_status(payment_status:, payment_refused:)
        if payment_status.to_s == "succeeded"
          update_invoice_payment_status(payment_status:)
        else
          invoice.with_lock("FOR NO KEY UPDATE") do
            if invoice.payment_succeeded?
              cancel_open_charge
            else
              update_invoice_payment_status(payment_status:, payment_refused:)
            end
          end
        end
      end

      # Settling the invoice asks for this cancellation too, but often before the charge has its provider id.
      def cancel_open_charge
        return unless %w[pending processing].include?(result.payment.payable_payment_status.to_s)

        ::PaymentProviders::CancelPaymentJob.perform_after_commit(result.payment)
      end

      def update_invoice_payment_status(payment_status:, payment_refused: false)
        params = {
          # NOTE: A proper `processing` payment status should be introduced for invoices
          payment_status: (payment_status.to_s == "processing") ? :pending : payment_status,
          ready_for_payment_processing: %w[pending failed].include?(payment_status.to_s)
        }

        if payment_status.to_s == "succeeded"
          total_paid_amount_cents = invoice.payments.where(payable_payment_status: :succeeded).sum(:amount_cents)
          params[:total_paid_amount_cents] = total_paid_amount_cents
        end

        Invoices::UpdateService.call!(
          provider_update: true,
          invoice:,
          params:,
          payment_refused:,
          webhook_notification: payment_status.to_sym == :succeeded
        )
      end

      def skip_error_webhook?(e)
        return true if e.result.payment.payable_payment_status&.to_sym == :pending

        [
          ::PaymentProviders::StripeProvider::AMOUNT_TOO_SMALL_ERROR_CODE,
          ::PaymentProviders::StripeProvider::NEED_3DS_ERROR_CODE
        ].include?(e.result.error_code)
      end

      def deliver_error_webhook(e)
        payment_result = e.result

        DeliverErrorWebhookService.call_async(invoice, {
          provider_customer_id: current_payment_provider_customer.provider_customer_id,
          provider_error: {
            message: payment_result.error_message,
            error_code: payment_result.error_code
          },
          error_details: e.original_error ? V1::Errors::ErrorSerializerFactory.new_instance(e.original_error).serialize : {}
        })
      end

      def payment_reference
        if invoice.gated?
          "#{invoice.billing_entity.name} - Invoice #{invoice.id}"
        else
          "#{invoice.billing_entity.name} - Invoice #{invoice.number}"
        end
      end

      def processing_payment
        @processing_payment ||= Payment.find_by(
          payable: invoice,
          payment_provider_id: current_payment_provider.id,
          payment_provider_customer_id: current_payment_provider_customer.id,
          amount_cents: invoice.total_amount_cents,
          amount_currency: invoice.currency,
          payable_payment_status: "processing"
        )
      end

      # NOTE: Returns PaymentMethod object or nil
      #       nil means: skip automatic payment (manual type or no payment method configured)
      #       payment_method_params takes precedence (used for retry with override)
      def determine_payment_method
        @determine_payment_method ||= PaymentMethods::DetermineService.call(
          invoice:, customer:, payment_method_params:
        ).payment_method
      end
    end
  end
end
