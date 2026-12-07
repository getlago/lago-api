# frozen_string_literal: true

module Invoices
  class SubscriptionService < BaseService
    Result = BaseResult[:invoice, :non_invoiceable_fees, :payment_term_groups]

    ACTIVATION_BILLING_REASONS = %i[subscription_starting upgrading].freeze

    def initialize(subscriptions:, timestamp:, invoicing_reason:, invoice: nil, skip_charges: false)
      @subscriptions = subscriptions
      @timestamp = timestamp
      @invoicing_reason = invoicing_reason
      @recurring = invoicing_reason.to_sym == :subscription_periodic

      @customer = subscriptions&.first&.customer
      @currency = subscriptions&.first&.plan&.amount_currency

      # NOTE: In case of retry when the creation process failed,
      #       and if the generating invoice was persisted,
      #       the process can be retried without creating a new invoice
      @invoice = invoice
      @skip_charges = skip_charges

      super
    end

    def call
      # Lock serializes billing with Subscriptions::TerminateService#with_lock so a
      # termination still open during the hourly run cannot leave the periodic biller
      # seeing an active subscription and double-finalizing the same period (#7164).
      with_subscription_locks { perform_call }
    end

    private

    def perform_call
      return result if active_subscriptions.empty? && recurring

      if mixed_billing_entities?
        return result.validation_failure!(errors: {billing_entity: ["mixed_billing_entities"]})
      end

      if mixed_purchase_order_numbers?
        return result.validation_failure!(errors: {purchase_order_number: ["mixed_purchase_order_numbers"]})
      end

      # NOTE: A term can change between grouping and billing. The groups let the caller bill each
      #       term apart; a given invoice already holds its frozen term, so a retry never re-checks.
      if invoice.nil? && mixed_payment_terms?
        result.payment_term_groups = payment_term_groups
        return result.validation_failure!(errors: {payment_term: ["mixed_payment_terms"]})
      end

      create_generating_invoice unless invoice
      invoice.status = :open if subscription_gated?
      result.invoice = invoice

      # Billing runs inside the lock's transaction, so this needs its own
      # savepoint to keep rolling partial fees back when it fails.
      fee_result = ActiveRecord::Base.transaction(requires_new: true) do
        context = grace_period? ? :draft : :finalize
        fee_result = Invoices::CalculateFeesService.call(
          invoice:,
          recurring:,
          context:
        )
        Invoices::ApplyInvoiceCustomSectionsService.call(
          invoice:,
          resources: subscriptions.map { |subscription| Invoices::ApplyInvoiceCustomSectionsService::Resource.from(resource: subscription) }
        )

        skip_payment_gating_for_zero_amount if subscription_payment_gated? && invoice.total_amount_cents.zero? && !invoice.tax_pending?

        set_invoice_generated_status unless invoice.pending?
        invoice.save!

        # NOTE: We don't want to raise error and corrupt DB commit if there is tax error.
        #       In that case we want fees to stay attached to the invoice. There is retry action that will enable users
        #       to finalize invoice
        fee_result.raise_if_error! unless tax_error?(fee_result)
        invoice.reload

        flag_lifetime_usage_for_refresh
        customer.flag_wallets_for_refresh if grace_period?
        fee_result
      end
      result.non_invoiceable_fees = fee_result.non_invoiceable_fees

      # non-invoiceable fees are created the first time, regardless of grace period.
      # Whenever the invoice is refreshed, the fees are not created again. (see `Fees::ChargeService.already_billed?`)
      # The webhook are sent whenever non-invoiceable fees are found in result.
      result.non_invoiceable_fees&.each do |fee|
        SendWebhookJob.perform_after_commit("fee.created", fee)
      end

      fill_daily_usage

      if tax_error?(fee_result)
        if grace_period?
          SendWebhookJob.perform_after_commit("invoice.drafted", invoice)
          Utils::ActivityLog.produce_after_commit(invoice, "invoice.drafted")
          notify_ready_to_finalize unless invoice.tax_pending?
        end

        return result
      end

      if subscription_gated?
        Invoices::Payments::CreateService.call_async(invoice:)
      elsif grace_period?
        SendWebhookJob.perform_after_commit("invoice.drafted", invoice)
        Utils::ActivityLog.produce_after_commit(invoice, "invoice.drafted")
        notify_ready_to_finalize unless invoice.tax_pending?
      else
        unless invoice.closed? # we dont need to send the webhooks if the invoice was closed ( skip 0 invoice setting )
          SendWebhookJob.perform_after_commit("invoice.created", invoice)
          Utils::ActivityLog.produce_after_commit(invoice, "invoice.created")
          GenerateDocumentsJob.perform_after_commit(invoice:, notify: should_deliver_finalized_email?)
          Integrations::Aggregator::Invoices::CreateJob.perform_after_commit(invoice:) if invoice.should_sync_invoice?
          Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_after_commit(invoice:) if invoice.should_sync_hubspot_invoice?
          Invoices::Payments::CreateService.call_async(invoice:)
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique
      return result if idempotent_duplicate_invoicing_reason?

      raise
    rescue BaseService::ServiceFailure => e
      raise unless e.code.to_s == "duplicated_invoices"
      raise unless idempotent_duplicate_invoicing_reason?

      result
    rescue ActiveRecord::StaleObjectError, BaseLockService::FailedToAcquireLock
      raise
    rescue => e
      result.fail_with_error!(e)
    end

    attr_accessor :subscriptions,
      :timestamp,
      :invoicing_reason,
      :recurring,
      :customer,
      :currency,
      :invoice,
      :skip_charges

    # Shared with TerminateService / gated cancellation so concurrent writers serialize on the
    # subscription row: the waiter reloads status (or the gating invoice) under the lock.
    def with_subscription_locks
      ActiveRecord::Base.transaction do
        lock_subscriptions!
        yield
      end
    end

    def lock_subscriptions!
      subscription_ids = subscriptions.map(&:id)

      if subscription_ids.empty?
        return
      end

      locked_subscriptions = Subscription
        .where(id: subscription_ids)
        .order(:id)
        .lock
        .index_by(&:id)

      self.subscriptions = subscriptions.map { |subscription| locked_subscriptions.fetch(subscription.id) }
    end

    def activation_billing?
      skip_charges && ACTIVATION_BILLING_REASONS.include?(invoicing_reason.to_sym)
    end

    def idempotent_duplicate_invoicing_reason?
      %i[subscription_periodic subscription_terminating].include?(invoicing_reason.to_sym)
    end

    def active_subscriptions
      @active_subscriptions ||= subscriptions.select(&:active?)
    end

    def subscription_gated?
      subscriptions.any?(&:gated?)
    end

    def subscription_payment_gated?
      subscriptions.any?(&:payment_gated?)
    end

    def skip_payment_gating_for_zero_amount
      gated = subscriptions.find(&:payment_gated?)
      Subscriptions::ActivationRules::Payment::EvaluateService.call!(
        rule: gated.activation_rules.payment.sole,
        status: :satisfied
      )
      Subscriptions::ActivationRules::ResolveSubscriptionStatusService.call!(subscription: gated)
    end

    def create_generating_invoice
      invoice_result = Invoices::CreateGeneratingService.call(
        customer:,
        billing_entity: invoice_billing_entity,
        invoice_type: :subscription,
        invoicing_reason:,
        currency:,
        datetime: Time.zone.at(timestamp),
        skip_charges:,
        purchase_order_number: subscriptions.first&.purchase_order_number,
        payment_term: resolved_payment_terms.first&.payment_term,
        payment_term_source: resolved_payment_term_source
      ) do |invoice|
        Invoices::CreateInvoiceSubscriptionService
          .call(invoice:, subscriptions:, timestamp:, invoicing_reason:)
          .raise_if_error!
      end

      invoice_result.raise_if_error!

      @invoice = invoice_result.invoice
    end

    def grace_period?
      return false if subscription_gated?

      @grace_period ||= customer.applicable_invoice_grace_period(billing_entity: invoice_billing_entity).positive?
    end

    def invoice_billing_entity
      subscriptions.first&.billing_entity || customer.billing_entity
    end

    def mixed_billing_entities?
      subscriptions.map(&:applicable_billing_entity_id).uniq.many?
    end

    def resolved_payment_terms
      @resolved_payment_terms ||= subscriptions.map do |subscription|
        PaymentTerms::ResolveService.call!(customer:, subscription:, billing_entity: invoice_billing_entity)
      end
    end

    def resolved_payment_term_source
      sources = resolved_payment_terms.map(&:source).uniq

      if sources.many?
        "mixed"
      else
        sources.first
      end
    end

    def mixed_payment_terms?
      resolved_payment_terms.map { |resolution| resolution.payment_term.grouping_key }.uniq.many?
    end

    def payment_term_groups
      subscriptions.zip(resolved_payment_terms)
        .group_by { |_subscription, resolution| resolution.payment_term.grouping_key }
        .values
        .map { |pairs| pairs.map(&:first) }
    end

    def mixed_purchase_order_numbers?
      subscriptions.map(&:purchase_order_number).uniq.many?
    end

    def set_invoice_generated_status
      return invoice.status = :draft if grace_period?

      Invoices::TransitionToFinalStatusService.call(invoice:)
    end

    def should_deliver_finalized_email?
      License.premium? &&
        invoice.billing_entity.email_settings.include?("invoice.finalized")
    end

    def flag_lifetime_usage_for_refresh
      LifetimeUsages::FlagRefreshFromInvoiceService.call(invoice:).raise_if_error!
    end

    def tax_error?(fee_result)
      return false if fee_result.success?

      fee_result.error.is_a?(BaseService::UnknownTaxFailure)
    end

    USAGE_TRACKABLE_REASONS = %i[subscription_periodic subscription_terminating].freeze
    def fill_daily_usage
      return unless invoice.organization.revenue_analytics_enabled?

      subscriptions = invoice
        .invoice_subscriptions
        .select { |is| USAGE_TRACKABLE_REASONS.include?(is.invoicing_reason.to_sym) }
        .map(&:subscription)
      return if subscriptions.blank?

      after_commit do
        DailyUsages::FillFromInvoiceJob.perform_later(invoice:, subscriptions:)
      end
    end

    def notify_ready_to_finalize
      SendWebhookJob.perform_after_commit("invoice.ready_to_finalize", invoice)
      Utils::ActivityLog.produce_after_commit(invoice, "invoice.ready_to_finalize")
    end
  end
end
