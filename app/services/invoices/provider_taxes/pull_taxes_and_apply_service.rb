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

        @requested_on = @contract_issuing_date = nil
        finalizes_before_payment = invoice.credit_purchase_finalizes_before_payment?
        wallet_contract = invoice.contract? && invoice.pending? && invoice.organization.catalog_wallets_enabled?
        if wallet_contract && before_tax_payment_possible?
          rate_limit_error = Integrations::Aggregator::Taxes::Invoices::CreateService.new(invoice:).rate_limit_error
          invoice.with_lock do
            next unless invoice.pending? && invoice.tax_pending?

            finalize_contract(rate_limit_error)
          end
        end

        unless result.invoice
          # A stale job must not submit an invoice another worker has already finalized.
          if wallet_contract
            invoice.reload
            return result unless invoice.pending? && invoice.tax_pending?
          end

          clear_tax_errors
          taxes_result = fetch_taxes
          return record_failure(taxes_result.error) unless taxes_result.success?

          ActiveRecord::Base.transaction(requires_new: @contract_issuing_date.present?) do
            invoice.reload
            apply_taxes(taxes_result.fees, finalizes_before_payment:)
          end
        end
        return result unless result.invoice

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

      def before_tax_payment_possible?
        wallets = customer.catalog_wallets.with_discarded.tax_on_purchase
          .where(contract_id: invoice.contract_fees.select(:contract_id))
        # A retry must reuse an earlier debit even if the wallet is now empty or closed.
        debits = CatalogWalletTransaction.outbound.invoice_application.where(organization_id: invoice.organization_id, invoice:)
        wallets.kept.not_terminated.where(balance_cents: 1..)
          .or(wallets.where(id: debits.select(:catalog_wallet_id))).exists?
      end

      # A failed request must leave the original fees and wallet entries available for a retry.
      # Keep the invoice lock while recording the failure, but roll the payment back first.
      def finalize_contract(rate_limit_error)
        taxes_result = nil
        ActiveRecord::Base.transaction(requires_new: true) do
          paid = Credits::ApplyWalletsService.call!(invoice:, before_tax: true, full_coverage_only: rate_limit_error.present?)
          fully_covered = paid.prepaid_credit_amount_cents.positive? && invoice.fees.none?(&:taxable?)
          raise rate_limit_error if rate_limit_error && !fully_covered

          # The wallet may cover none of these products. Fetch taxes after releasing the locks in that case.
          next if paid.prepaid_credit_amount_cents.zero?

          clear_tax_errors
          unless fully_covered
            invoice.sub_total_excluding_taxes_amount_cents -= paid.prepaid_credit_amount_cents
            taxes_result = fetch_taxes
            taxes_result.raise_if_error!
          end

          apply_taxes(taxes_result ? taxes_result.fees : [], finalizes_before_payment: false)
        end
      rescue BaseService::FailedResult
        raise unless taxes_result&.failure?

        invoice.reload
        record_failure(taxes_result.error)
      end

      def clear_tax_errors
        invoice.error_details.tax_error.discard_all # rubocop:disable Lago/DiscardAll
      end

      def fetch_taxes
        # The pay-in-advance fees of a regenerated advance_charges invoice were already committed one by one.
        if invoice.draft? || invoice.gated? || invoice.regenerated_advance_charges?
          # Saved with these taxes: once finalized, the purchase is sent to the provider with its issuing date.
          @purchase_issuing_date = invoice.issuing_date_on_finalization if invoice.credit_purchase?
          invoice.with(issuing_date: @purchase_issuing_date || invoice.issuing_date) do
            Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(invoice:, fees: invoice.fees, allow_fonoa: true)
          end
        else
          # Keep the projection on failure, and save the date sent to the provider on success.
          # Fonoa stores the transaction date of every invoice.
          if invoice.contract? || fonoa_customer?
            @requested_on = Time.current.in_time_zone(customer.applicable_timezone).to_date
            @contract_issuing_date = invoice.issuing_date_on_finalization
          end
          invoice.with(issuing_date: @contract_issuing_date || invoice.issuing_date) do
            Integrations::Aggregator::Taxes::Invoices::CreateService.call(invoice:, fees: invoice.fees, allow_fonoa: true)
          end
        end
      end

      def record_failure(error)
        if invoice.credit_purchase?
          Invoices::CloseCreditPurchaseService.call!(
            invoice:,
            error_code: error.code,
            error_message: error.error_message,
            notify_customer: true
          )
          return result
        end

        Invoices::ProviderTaxes::RecordTaxErrorService.call!(
          invoice:,
          code: error.code,
          message: error.error_message
        )
        invoice.tax_status = "failed"
        invoice.status = "failed" unless invoice.draft?
        invoice.save!

        notify_ready_to_finalize
        result
      end

      def apply_taxes(provider_taxes, finalizes_before_payment:)
        return if invoice.finalized? || invoice.voided? || invoice.closed?

        check_tax_date!(@requested_on, @contract_issuing_date) if @contract_issuing_date
        old_total_amount_cents = invoice.total_amount_cents

        unless invoice.draft?
          invoice.issuing_date = @contract_issuing_date || @purchase_issuing_date || invoice.issuing_date_on_finalization
          invoice.payment_due_date = invoice.snapshotted_payment_term.due_date_for(invoice.issuing_date)
        end

        Invoices::ComputeAmountsFromFees.call!(invoice:, provider_taxes:)

        create_credit_note_credit if should_create_credit_note_credit?
        create_applied_prepaid_credit if should_create_applied_prepaid_credit?

        invoice.payment_status = invoice.total_amount_cents.positive? ? :pending : :succeeded
        invoice.tax_status = "succeeded"

        skip_payment_gating_for_zero_amount if invoice.subscription_payment_gated? && invoice.total_amount_cents.zero?

        Invoices::TransitionToFinalStatusService.call!(invoice:) unless invoice.draft?

        invoice.save!
        check_tax_date!(@requested_on, @contract_issuing_date) if @contract_issuing_date && invoice.finalized?
        Integrations::Aggregator::Taxes::Invoices::AfterFinalizeService.call!(invoice:)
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

      def fonoa_customer?
        customer.tax_customer.is_a?(IntegrationCustomers::FonoaCustomer)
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
