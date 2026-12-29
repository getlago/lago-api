# frozen_string_literal: true

module Invoices
  class RegenerateFromVoidedService < BaseService
    Result = BaseResult[:invoice]

    def initialize(voided_invoice:, fees_params:, purchase_order_number: :inherit)
      @voided_invoice = voided_invoice
      @fees_params = fees_params
      @purchase_order_number = purchase_order_number
      @regenerated_invoice = nil
      super
    end

    activity_loggable(
      action: "invoice.regenerated",
      record: -> { voided_invoice }
    )

    def call
      return result.not_found_failure!(resource: "invoice") unless voided_invoice
      return result.not_allowed_failure!(code: "product_catalog_invoice_not_regenerable") if voided_invoice.product_catalog?
      # Checked before the transaction: AdjustedFees::CreateService refuses it with call!, which would raise a server error.
      return result.single_validation_failure!(field: :unit_amount_cents, error_code: "value_is_out_of_range") if unit_amount_out_of_range?

      ActiveRecord::Base.transaction do
        # Locked before the subscription locks, so a concurrent request for the same invoice is
        # refused below once the first replacement commits, instead of timing out on those locks.
        voided_invoice.lock!
        return result.forbidden_failure!(code: "status_not_voided") unless voided_invoice.voided? # rubocop:disable Rails/TransactionExitStatement
        return result.forbidden_failure!(code: "invoice_already_regenerated") if already_regenerated? # rubocop:disable Rails/TransactionExitStatement

        lock_progressive_billing_subscriptions
        create_regenerated_invoice
        create_invoice_subscriptions
        process_fees
        adjust_fees
        assign_applied_usage_thresholds
        assign_applied_wallet_expiration
        Invoices::ApplyInvoiceCustomSectionsService.call!(invoice: regenerated_invoice)
        regenerated_invoice.fees_amount_cents = regenerated_invoice.fees.sum(:amount_cents)
        regenerated_invoice.sub_total_excluding_taxes_amount_cents = regenerated_invoice.fees.sum(:amount_cents)

        # apply taxes credits and coupons
        Credits::ProgressiveBillingService.call!(invoice: regenerated_invoice)
        Credits::AppliedCouponsService.call!(invoice: regenerated_invoice) if should_create_coupon_credit?
        totals_result = Invoices::ComputeTaxesAndTotalsService.call(invoice: regenerated_invoice, finalizing: true)

        # We intentionally return early from the transaction block if tax computation fails this is an async call,
        # we still want to persist the regenerated invoice in its current state it will be finalized later when
        # we get the taxes back check Invoices::ProviderTaxes::PullTaxesAndApplyJob.perform_later(invoice:)
        if !totals_result.success? && regenerated_invoice.tax_status == "pending"
          result.invoice = regenerated_invoice
          return result # rubocop:disable Rails/TransactionExitStatement
        end

        create_credit_note_credit if should_create_credit_note_credit?
        create_applied_prepaid_credit if should_create_applied_prepaid_credit?
        regenerated_invoice.payment_status = regenerated_invoice.total_amount_cents.positive? ? :pending : :succeeded
        regenerated_invoice.issuing_date = issuing_date
        regenerated_invoice.payment_due_date = payment_due_date
        Invoices::TransitionToFinalStatusService.call!(invoice: regenerated_invoice)
        regenerated_invoice.save!
      end

      result.invoice = regenerated_invoice

      call_invoice_finalization_jobs(regenerated_invoice)

      result
    rescue BaseLockService::FailedToAcquireLock
      result.lock_acquisition_failure!(message: "subscription lock not acquired")
    rescue BaseService::FailedResult => e
      # The amount of a units-only adjustment comes from the charge model, so it is only known inside the transaction.
      raise unless units_out_of_range?(e.result.error)

      result.single_validation_failure!(field: :units, error_code: "value_is_out_of_range")
    end

    private

    attr_accessor :regenerated_invoice
    attr_reader :voided_invoice, :fees_params, :purchase_order_number

    delegate :customer, to: :voided_invoice

    # Any replacement counts, whatever its status: a failed one is retried and a tax-pending one
    # is finalized later, so a second one would bill the customer twice.
    def already_regenerated?
      voided_invoice.organization.invoices.where(voided_invoice_id: voided_invoice.id).exists?
    end

    def issuing_date
      @issuing_date ||= Time.current.in_time_zone(customer.applicable_timezone).to_date
    end

    def payment_due_date
      @payment_due_date ||= regenerated_invoice.snapshotted_payment_term.due_date_for(issuing_date)
    end

    def should_create_credit_note_credit?
      return false unless regenerated_invoice.total_amount_cents&.positive?

      true
    end

    # A regenerated advance_charges invoice applies no coupon and no wallet.
    def should_create_coupon_credit?
      return false if regenerated_invoice.regenerated_advance_charges?
      return false unless regenerated_invoice.fees_amount_cents&.positive?

      true
    end

    def should_create_applied_prepaid_credit?
      return false if regenerated_invoice.regenerated_advance_charges?

      regenerated_invoice.total_amount_cents&.positive? && wallets.any?
    end

    def wallets
      @wallets ||= voided_invoice.customer.wallets.active.with_positive_balance
    end

    def create_applied_prepaid_credit
      prepaid_credit_result = Credits::AppliedPrepaidCreditsService.call!(invoice: regenerated_invoice)
      refresh_amounts(credit_amount_cents: prepaid_credit_result.prepaid_credit_amount_cents)
    end

    def create_credit_note_credit
      credit_result = Credits::CreditNoteService.call!(invoice: regenerated_invoice)

      refresh_amounts(credit_amount_cents: credit_result.credits.sum(&:amount_cents)) if credit_result.credits
    end

    def refresh_amounts(credit_amount_cents:)
      regenerated_invoice.total_amount_cents -= credit_amount_cents
    end

    def adjust_fees
      subunit = regenerated_invoice.total_amount.currency.subunit_to_unit

      regenerated_invoice.fees.each do |fee|
        adjusted_fee = fee.adjusted_fee
        next unless adjusted_fee

        if fee.fee_type == "charge"
          properties = fee.charge_filter&.properties || fee.charge.properties

          result = Fees::InitFromAdjustedChargeFeeService.call!(
            adjusted_fee:,
            boundaries: fee.properties,
            properties:
          )

          updated = result.fee
          fee.assign_attributes(
            updated.attributes.slice(
              "invoice_display_name",
              "charge_id",
              "subscription_id",
              "units",
              "unit_amount_cents",
              "precise_unit_amount",
              "amount_cents",
              "precise_amount_cents",
              "amount_details",
              "charge_filter"
            )
          )
        elsif fee.fee_type == "fixed_charge"
          result = Fees::InitFromAdjustedFixedChargeFeeService.call!(
            adjusted_fee:,
            boundaries: fee.properties,
            properties: fee.fixed_charge.properties
          )

          updated = result.fee
          fee.assign_attributes(
            updated.attributes.slice(
              "invoice_display_name",
              "fixed_charge_id",
              "subscription_id",
              "units",
              "unit_amount_cents",
              "precise_unit_amount",
              "amount_cents",
              "precise_amount_cents",
              "amount_details"
            )
          )
        else
          fee.invoice_display_name = adjusted_fee.invoice_display_name
          fee.charge_id = adjusted_fee.charge_id if adjusted_fee.charge_id.present?
          fee.subscription_id = adjusted_fee.subscription_id if adjusted_fee.subscription_id.present?
          fee.units = adjusted_fee.units if adjusted_fee.units.present?

          units = fee.units.to_d

          if adjusted_fee.adjusted_units?
            unit_cents = fee.unit_amount_cents
            amount_cents = (units * unit_cents).round
            precise_unit_amount = unit_cents.to_d / subunit
          else
            unit_cents = adjusted_fee.unit_precise_amount_cents
            amount_cents = (units * unit_cents).round
            precise_unit_amount = unit_cents / subunit
          end

          fee.unit_amount_cents = unit_cents.round
          fee.precise_unit_amount = precise_unit_amount
          fee.amount_cents = amount_cents
          fee.precise_amount_cents = units * unit_cents
        end

        fee.save!
      end
    end

    # Held until this transaction ends, so the regenerated invoice and a new progressive billing
    # invoice of the subscription cannot both credit the same previous progressive billing invoice.
    def lock_progressive_billing_subscriptions
      return unless voided_invoice.progressive_billing?

      voided_invoice.subscriptions.order(:id).each do |subscription|
        Subscriptions::LockService.call(subscription:) { nil }
      end
    end

    def assign_applied_usage_thresholds
      return unless voided_invoice.progressive_billing?

      voided_invoice.applied_usage_thresholds.find_each do |applied_usage_threshold|
        applied_usage_threshold.dup.tap do |duplicate|
          duplicate.invoice = regenerated_invoice
          duplicate.save!
        end
      end
    end

    def assign_applied_wallet_expiration
      voided_invoice.applied_wallet_expiration&.dup&.update!(invoice: regenerated_invoice)
    end

    def voided_invoice_fees
      @voided_invoice_fees ||= voided_invoice.fees.where(id: fees_params.map { |fee| fee[:id] }.compact).index_by(&:id)
    end

    def unit_amount_out_of_range?
      fees_params.any? do |fee_params|
        fee_params[:unit_amount_cents].present? &&
          AdjustedFee.unit_precise_amount_out_of_range?(fee_params[:unit_amount_cents], currency: voided_invoice.currency, units: fee_params[:units])
      end
    end

    def units_out_of_range?(error)
      error.is_a?(BaseService::ValidationFailure) && error.messages[:units]&.include?("value_is_out_of_range")
    end

    def process_fees
      fees_params.each do |fee_params|
        if fee_params[:id].present?
          voided_fee = voided_invoice_fees[fee_params[:id]]
          dup_fee = duplicate_fee(voided_fee, fee_params) if voided_fee
        end

        adjusted_fee_params = {
          invoice_display_name: fee_params.key?(:invoice_display_name) ? fee_params[:invoice_display_name] : dup_fee&.invoice_display_name,
          units: fee_params[:units],
          charge_id: fee_params[:charge_id],
          charge_filter_id: fee_params[:charge_filter_id],
          subscription_id: fee_params[:subscription_id]
        }
        adjusted_fee_params[:unit_precise_amount] = fee_params[:unit_amount_cents] if fee_params[:unit_amount_cents].present?
        adjusted_fee_params[:fee_id] = dup_fee.id if dup_fee

        AdjustedFees::CreateService.call!(
          invoice: regenerated_invoice,
          params: adjusted_fee_params,
          regenerating_voided: true
        )
      end
    end

    def duplicate_fee(voided_fee, fee_params)
      dup_fee = voided_fee.dup
      dup_fee.invoice = regenerated_invoice
      dup_fee.payment_status = :pending
      dup_fee.taxes_amount_cents = 0
      dup_fee.taxes_precise_amount_cents = 0
      dup_fee.precise_coupons_amount_cents = 0
      dup_fee.progressive_billing_credit_amount_cents = 0
      dup_fee.taxes_base_rate = 0
      dup_fee.taxes_rate = 0
      dup_fee.original_fee = voided_fee.original_fee || voided_fee
      dup_fee.save!

      return dup_fee if adjusting_units?(voided_fee, fee_params)

      voided_fee.presentation_breakdowns.each do |breakdown|
        dup_fee.presentation_breakdowns.create!(
          organization_id: breakdown.organization_id,
          presentation_by: breakdown.presentation_by,
          units: breakdown.units
        )
      end

      dup_fee
    end

    def adjusting_units?(voided_fee, fee_params)
      return true if fee_params[:units].blank?

      BigDecimal(fee_params[:units].to_s) != voided_fee.units
    end

    def create_invoice_subscriptions
      voided_invoice.invoice_subscriptions.each do |subscription|
        subscription.update!(regenerated_invoice_id: regenerated_invoice.id)

        subscription.dup.tap do |dup|
          dup.invoice = regenerated_invoice
          dup.regenerated_invoice_id = nil
          dup.save!
        end
      end
    end

    def create_regenerated_invoice
      @regenerated_invoice = Invoices::CreateGeneratingService.call!(
        customer: voided_invoice.customer,
        invoice_type: voided_invoice.invoice_type,
        currency: voided_invoice.currency,
        datetime: voided_invoice.created_at,
        billing_entity: voided_invoice.billing_entity,
        payment_term: voided_invoice.snapshotted_payment_term,
        payment_term_source: voided_invoice.payment_term_source,
        progressive_billing_trigger: voided_invoice.progressive_billing_trigger,
        connections: voided_invoice_connections
      ).invoice.tap do |invoice|
        invoice.update!(
          voided_invoice_id: voided_invoice.id,
          purchase_order_number: resolved_purchase_order_number
        )

        Invoices::RefreshSearchTermsService.call!(invoice:)
      end
    end

    def voided_invoice_connections
      voided_invoice.invoice_connections.to_h do |invoice_connection|
        [invoice_connection.category, invoice_connection.connection]
      end
    end

    def resolved_purchase_order_number
      if purchase_order_number == :inherit
        voided_invoice.purchase_order_number
      else
        purchase_order_number
      end
    end

    def call_invoice_finalization_jobs(invoice)
      return if invoice.closed?

      SendWebhookJob.perform_later("invoice.created", invoice)
      Utils::ActivityLog.produce(invoice, "invoice.created")
      GenerateDocumentsJob.perform_later(invoice:, notify: should_deliver_email?)
      Integrations::Aggregator::Invoices::CreateJob.perform_later(invoice:) if invoice.should_sync_invoice?
      Integrations::Aggregator::Invoices::Hubspot::CreateJob.perform_later(invoice:) if invoice.should_sync_hubspot_invoice?
      Invoices::Payments::CreateService.call_async(invoice:)
    end

    def should_deliver_email?
      License.premium? && regenerated_invoice.billing_entity.email_settings.include?("invoice.finalized")
    end
  end
end
