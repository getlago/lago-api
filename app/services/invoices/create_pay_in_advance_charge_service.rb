# frozen_string_literal: true

module Invoices
  class CreatePayInAdvanceChargeService < BaseService
    Result = BaseResult[:invoice, :invoice_id]

    def initialize(timestamp:, metered_item:, billing_context:)
      @metered_item = metered_item
      @billing_context = billing_context
      @timestamp = timestamp

      super
    end

    def call
      settle_due_grants if billing_context.contract? && billing_context.organization.catalog_wallets_enabled?
      with_advance_state_lock { create_invoice }
      result
    end

    private

    def create_invoice
      fee_result = generate_fees
      fees = fee_result.fees
      return result if fees.none?

      tax_deferred = false

      ApplicationRecord.transaction do
        create_generating_invoice
        fees.each { |f| f.update!(invoice:) }
        fee_result.cached_aggregations.each(&:save!)

        invoice.fees_amount_cents = invoice.fees.sum(:amount_cents)
        invoice.sub_total_excluding_taxes_amount_cents = invoice.fees_amount_cents
        Credits::AppliedCouponsService.call(invoice:) if invoice.fees_amount_cents&.positive?

        # NOTE: Custom sections are applied before computing taxes so they are persisted even when
        #       tax computation is deferred to a tax provider (the `next` below skips the rest of the block).
        Invoices::ApplyInvoiceCustomSectionsService.call(
          invoice:,
          resources: [Invoices::ApplyInvoiceCustomSectionsService::Resource.from(resource: billing_context.subscription || billing_context.contract)]
        )

        totals_result = Invoices::ComputeTaxesAndTotalsService.call(invoice:)
        if totals_result.failure? && totals_result.error.is_a?(BaseService::UnknownTaxFailure)
          tax_deferred = true
          next
        end
        totals_result.raise_if_error!

        create_credit_note_credit
        create_applied_prepaid_credit if should_create_applied_prepaid_credit?

        invoice.payment_status = invoice.total_amount_cents.positive? ? :pending : :succeeded
        Invoices::TransitionToFinalStatusService.call(invoice:)
        invoice.save!
      end

      result.invoice = invoice

      if tax_deferred
        deliver_fee_webhooks
        return result
      end

      unless invoice.closed?
        deliver_webhooks
        Utils::ActivityLog.produce(invoice, "invoice.created")
        GenerateDocumentsJob.perform_later(invoice:, notify: should_deliver_email?)
        Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:) if invoice.should_sync_invoice?
        Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_later(invoice:) if invoice.should_sync_hubspot_invoice?
        Invoices::Payments::CreateService.call_async(invoice:)
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue Sequenced::SequenceError, ActiveRecord::StaleObjectError, BaseLockService::FailedToAcquireLock
      raise
    rescue ActiveRecord::RecordNotUnique
      result.single_validation_failure!(
        field: :pay_in_advance_event_transaction_id,
        error_code: "pay_in_advance_fee_already_exists"
      )
    rescue => e
      result.fail_with_error!(e)
    end

    attr_reader :timestamp, :invoice, :metered_item, :billing_context

    delegate :event, to: :metered_item

    # Subscription charges are not serialized yet.
    def with_advance_state_lock(&)
      return yield unless metered_item.billing_segment

      Contracts::AdvanceStateLockService.call(
        contract: metered_item.contract,
        product: metered_item.invoiceable,
        product_filter: metered_item.contract_rate_card.rate_card.product_filter,
        &
      )
    end

    def settle_due_grants
      now = Time.current
      contract = billing_context.contract
      catalog_wallets = CatalogWallet.where(
        organization_id: contract.organization_id,
        id: contract.billing_cycle_credit_allocations.due_for_grant(now).select(:catalog_wallet_id)
      ).order(:id)

      catalog_wallets.each do |catalog_wallet|
        settle_result = CatalogWallets::SettleDueGrantsService.call(catalog_wallet:, timestamp: now)
        next unless settle_result.failure?

        Sentry.capture_exception(
          settle_result.error,
          extra: {organization_id: contract.organization_id, contract_id: contract.id, catalog_wallet_id: catalog_wallet.id}
        )
      end
    end

    def create_generating_invoice
      invoice_result = Invoices::CreateGeneratingService.call(
        customer: billing_context.customer,
        invoice_type: billing_context.contract? ? :contract : :subscription,
        currency: metered_item.currency.iso_code,
        datetime: Time.zone.at(timestamp),
        charge_in_advance: true,
        invoice_id: result.invoice_id,
        billing_entity: billing_context.applicable_billing_entity,
        purchase_order_number: billing_context.purchase_order_number,
        subscription: billing_context.subscription,
        connections: billing_context.connection_snapshot
      ) do |invoice|
        create_invoice_subscription(invoice:) if billing_context.subscription?
      end
      invoice_result.raise_if_error!
      @invoice = invoice_result.invoice
    end

    def create_invoice_subscription(invoice:)
      Invoices::CreateInvoiceSubscriptionService
        .call(invoice:, subscriptions: [billing_context.subscription], timestamp:, invoicing_reason: :in_advance_charge)
        .raise_if_error!
    end

    def generate_fees
      Fees::CreatePayInAdvanceService.call!(metered_item:, billing_context:, estimate: true).tap do |fee_result|
        result.invoice_id = fee_result.invoice_id
      end
    end

    def deliver_webhooks
      deliver_fee_webhooks
      SendWebhookJob.perform_later("invoice.created", invoice)
    end

    def deliver_fee_webhooks
      invoice.fees.each { |f| SendWebhookJob.perform_later("fee.created", f) }
    end

    def should_deliver_email?
      License.premium? && invoice.billing_entity.email_settings.include?("invoice.finalized")
    end

    def should_create_applied_prepaid_credit?
      invoice.total_amount_cents&.positive?
    end

    def create_credit_note_credit
      credit_result = Credits::CreditNoteService.call(invoice:)
      credit_result.raise_if_error!

      refresh_amounts(credit_amount_cents: credit_result.credits.sum(&:amount_cents)) if credit_result.credits
    end

    def create_applied_prepaid_credit
      prepaid_credit_result = Credits::ApplyWalletsService.call!(invoice:)
      refresh_amounts(credit_amount_cents: prepaid_credit_result.prepaid_credit_amount_cents)
    end

    def refresh_amounts(credit_amount_cents:)
      invoice.total_amount_cents -= credit_amount_cents
    end
  end
end
