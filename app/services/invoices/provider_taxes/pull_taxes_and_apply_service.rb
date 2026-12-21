# frozen_string_literal: true

module Invoices
  module ProviderTaxes
    class PullTaxesAndApplyService < BaseService
      Result = BaseResult[:invoice]
      IssuingDateChanged = Class.new(StandardError)

      def initialize(invoice:)
        @invoice = invoice

        super
      end

      def call
        return result.not_found_failure!(resource: "invoice") unless invoice
        return result.not_found_failure!(resource: "integration_customer") unless customer.tax_customer
        return result unless invoice.pending? || invoice.draft? || invoice.gated?
        return result unless invoice.tax_pending?

        invoice.error_details.tax_error.discard_all # rubocop:disable Lago/DiscardAll
        return call_under_fonoa_lock if fonoa_finalize? && !@fonoa_locked
        # The pay-in-advance fees of a regenerated advance_charges invoice were already committed one by one.
        taxes_result = if fonoa_customer?
          # Fonoa stores the transaction date, so the invoice is saved below with the date sent.
          fonoa_issuing_date = invoice.issuing_date_on_finalization unless invoice.draft?
          if invoice.contract? && !draft_calculation?
            requested_on = Time.current.in_time_zone(customer.applicable_timezone).to_date
            contract_issuing_date = fonoa_issuing_date
          end
          fonoa_taxes(fonoa_issuing_date)
        elsif invoice.draft? || invoice.gated? || invoice.regenerated_advance_charges?
          Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(invoice:, fees: invoice.fees)
        else
          # Keep the projection on failure, and save the date sent to the provider on success.
          if invoice.contract?
            requested_on = Time.current.in_time_zone(customer.applicable_timezone).to_date
            contract_issuing_date = invoice.issuing_date_on_finalization
          end
          invoice.with(issuing_date: contract_issuing_date || invoice.issuing_date) do
            Integrations::Aggregator::Taxes::Invoices::CreateService.call(invoice:, fees: invoice.fees)
          end
        end

        unless taxes_result.success?
          if invoice.credit_purchase?
            Invoices::CloseCreditPurchaseService.call!(
              invoice:,
              error_code: taxes_result.error.code,
              error_message: taxes_result.error.error_message,
              notify_customer: true
            )
            return result
          end

          Invoices::ProviderTaxes::RecordTaxErrorService.call!(
            invoice:,
            code: taxes_result.error.code,
            message: taxes_result.error.error_message
          )
          invoice.tax_status = "failed"
          invoice.status = "failed" unless invoice.draft?
          invoice.save!

          notify_ready_to_finalize
          return result
        end

        provider_taxes = taxes_result.fees
        finalizes_before_payment = invoice.credit_purchase_finalizes_before_payment?

        ActiveRecord::Base.transaction(requires_new: contract_issuing_date.present?) do
          invoice.reload
          return result if invoice.finalized? || invoice.voided? || invoice.closed?

          check_tax_date!(requested_on, contract_issuing_date) if contract_issuing_date
          old_total_amount_cents = invoice.total_amount_cents

          unless invoice.draft?
            invoice.issuing_date = contract_issuing_date || fonoa_issuing_date || invoice.issuing_date_on_finalization
            invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)
          end

          Invoices::ComputeAmountsFromFees.call(invoice:, provider_taxes:)
          check_fonoa_taxes!(provider_taxes)

          create_credit_note_credit if should_create_credit_note_credit?
          create_applied_prepaid_credit if should_create_applied_prepaid_credit?

          invoice.payment_status = invoice.total_amount_cents.positive? ? :pending : :succeeded
          invoice.tax_status = "succeeded"

          skip_payment_gating_for_zero_amount if invoice.subscription_payment_gated? && invoice.total_amount_cents.zero?

          Invoices::TransitionToFinalStatusService.call(invoice:) unless invoice.draft?

          invoice.save!
          check_tax_date!(requested_on, contract_issuing_date) if contract_issuing_date && invoice.finalized?
          store_fonoa_calculation(taxes_result)
          # In a job: before the commit its contract lock would follow the wallet payment's locks, and a failure after it
          # would skip the finalized invoice's webhook, documents and payment below.
          RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob.perform_after_commit(invoice) if invoice.contract? && !invoice.draft?
          Invoices::FinalizeCreditPurchaseJob.perform_after_commit(invoice) if finalizes_before_payment
          if invoice.draft? && old_total_amount_cents != invoice.total_amount_cents
            customer.flag_wallets_for_refresh
            Invoices::FlagContractWalletsForRefreshService.call(invoice:)
          end
          invoice.reload

          result.invoice = invoice
        end

        if invoice.gated?
          # A purchase finalized before its payment requests it once finalized.
          Invoices::Payments::CreateService.call_async(invoice:) unless finalizes_before_payment
        elsif invoice.finalized?
          SendWebhookJob.perform_later("invoice.created", invoice)
          Utils::ActivityLog.produce(invoice, "invoice.created")
          GenerateDocumentsJob.perform_later(invoice:, notify: should_deliver_email?)
          Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:) if invoice.should_sync_invoice?
          Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_later(invoice:) if invoice.should_sync_hubspot_invoice?
          Invoices::Payments::CreateService.call_async(invoice:)
        elsif invoice.draft?
          notify_ready_to_finalize
        end

        result
      rescue IssuingDateChanged
        # Both providers adjust the transaction keyed by invoice ID. Retry outside the transaction.
        raise if @corrected

        @corrected = true
        invoice.reload
        retry
      rescue Integrations::Fonoa::Taxes::Error => e
        # The transaction rolled back: record the refusal as a failed calculation, outside of it.
        raise if @fonoa_refusal

        @fonoa_refusal = e
        invoice.reload
        retry
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue ActiveRecord::InvalidForeignKey
        # NOTE: A draft invoice has been refreshed while the taxes were applied
        raise unless invoice.draft?
        result
      rescue BaseService::FailedResult => e
        e.result
      end

      private

      attr_accessor :invoice

      # A finalize call stores the calculation Fonoa will commit, so it runs under the lock CommitService takes.
      # The lock holds no transaction, which keeps the HTTP call outside of any.
      def call_under_fonoa_lock
        Integrations::Fonoa::Taxes::InvoiceLockService.call(invoice:) do
          @fonoa_locked = true
          # A run that waited for the lock may find the invoice already taxed by the run that held it.
          invoice.reload
          call
        end.value
      end

      def fonoa_taxes(issuing_date)
        taxes_result = if @fonoa_refusal
          BaseService::Result.new.service_failure!(code: @fonoa_refusal.code, message: @fonoa_refusal.message)
        else
          Integrations::Fonoa::Taxes::CalculateService.call(invoice:, fees: invoice.fees, finalized: fonoa_finalize?, issuing_date:)
        end

        # The aggregator services send this webhook themselves, and the closing of a credit purchase does too.
        send_fonoa_error_webhook(taxes_result.error) unless taxes_result.success? || invoice.credit_purchase?
        taxes_result
      end

      def send_fonoa_error_webhook(error)
        SendWebhookJob.perform_later(
          "customer.tax_provider_error",
          customer,
          **Integrations::Aggregator::BaseService.tax_error_webhook_options(
            integration: customer.fonoa_customer.integration, code: error.code, message: error.error_message
          )
        )
      end

      def fonoa_customer?
        customer.tax_customer.is_a?(IntegrationCustomers::FonoaCustomer)
      end

      # The pay-in-advance fees of a regenerated advance_charges invoice were already committed one by one.
      def draft_calculation?
        invoice.draft? || invoice.gated? || invoice.regenerated_advance_charges?
      end

      # The credit purchase takes the draft calculation: its taxes are recomputed when it settles.
      def fonoa_finalize?
        fonoa_customer? && !draft_calculation? && !invoice.credit_purchase?
      end

      def check_fonoa_taxes!(provider_taxes)
        return unless fonoa_customer?
        return if invoice.taxes_amount_cents == provider_taxes.sum(&:tax_amount_cents)

        raise Integrations::Fonoa::Taxes::Error.new(
          code: "amount_mismatch",
          message: "Invoice taxes do not match the Fonoa line taxes"
        )
      end

      def store_fonoa_calculation(taxes_result)
        return unless fonoa_finalize? && invoice.finalized?

        calculation_id = taxes_result.calculation_id
        return if calculation_id.blank?

        IntegrationResource.create!(
          organization_id: invoice.organization_id,
          integration: customer.fonoa_customer.integration,
          syncable: invoice,
          external_id: calculation_id,
          resource_type: :invoice
        )
        Integrations::Fonoa::Taxes::CommitJob.perform_after_commit(invoice)
      end

      def check_tax_date!(requested_on, sent_date)
        finalized_on = (invoice.finalized_at || Time.current).in_time_zone(customer.applicable_timezone).to_date
        return if finalized_on == requested_on

        raise IssuingDateChanged if invoice.issuing_date_on_finalization != sent_date
      end

      def notify_ready_to_finalize
        return unless invoice.draft?
        SendWebhookJob.perform_later("invoice.ready_to_finalize", invoice)
        Utils::ActivityLog.produce(invoice, "invoice.ready_to_finalize")
      end

      def skip_payment_gating_for_zero_amount
        gated = invoice.subscriptions.find(&:payment_gated?)
        return unless gated

        Subscriptions::ActivationRules::Payment::EvaluateService.call!(
          rule: gated.activation_rules.payment.sole,
          status: :satisfied
        )
        Subscriptions::ActivationRules::ResolveSubscriptionStatusService.call!(subscription: gated)
      end

      def should_deliver_email?
        License.premium? &&
          invoice.billing_entity.email_settings.include?("invoice.finalized")
      end

      def should_create_credit_note_credit?
        !invoice.draft? && invoice.applies_customer_credits?
      end

      # A regenerated advance_charges invoice does not use the wallets of the customer.
      def should_create_applied_prepaid_credit?
        if invoice.draft? || !invoice.applies_customer_credits? || invoice.regenerated_advance_charges?
          false
        else
          invoice.total_amount_cents&.positive?
        end
      end

      def create_credit_note_credit
        credit_result = Credits::CreditNoteService.call(invoice:)
        credit_result.raise_if_error!

        invoice.total_amount_cents -= credit_result.credits.sum(&:amount_cents) if credit_result.credits
      end

      def create_applied_prepaid_credit
        prepaid_credit_result = Credits::ApplyWalletsService.call!(invoice:)
        invoice.total_amount_cents -= prepaid_credit_result.prepaid_credit_amount_cents
      end

      def customer
        @customer ||= invoice.customer
      end
    end
  end
end
