# frozen_string_literal: true

module Invoices
  class RefreshDraftService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:, context: :refresh)
      @invoice = invoice
      @context = context

      super
    end

    def call
      return result.forbidden_failure! unless invoice.subscription? || invoice.contract?

      result.invoice = invoice
      return result unless invoice.draft?

      ActiveRecord::Base.transaction do
        invoice.update!(ready_to_be_refreshed: false) if invoice.ready_to_be_refreshed?
        old_total_amount_cents = invoice.total_amount_cents
        product_catalog_invoice = product_catalog_invoice?
        subscription_refresh_data = build_subscription_refresh_data unless product_catalog_invoice

        calculate_result = if product_catalog_invoice
          refresh_product_catalog_fees!
        else
          refresh_subscription_fees!(subscription_refresh_data)
        end

        Invoices::ApplyInvoiceCustomSectionsService.call(invoice:)
        refresh_subscription_credit_notes(subscription_refresh_data) unless product_catalog_invoice

        calculate_result.raise_if_error! unless tax_error?(calculate_result.error)

        if old_total_amount_cents != invoice.total_amount_cents
          flag_lifetime_usage_for_refresh unless product_catalog_invoice
          invoice.customer.flag_wallets_for_refresh
        end
        # Whatever the total: the same total can be split differently between the contract's wallets.
        Invoices::FlagContractWalletsForRefreshService.call(invoice:) if product_catalog_invoice

        preserve_subscription_fee_creation_date unless product_catalog_invoice

        return result if tax_error?(calculate_result.error) # rubocop:disable Rails/TransactionExitStatement

        if invoice.should_update_hubspot_invoice?
          Integrations::Aggregator::Invoices::Hubspot::UpdateJob.perform_after_commit(invoice: invoice.reload)
        end
      end

      result
    rescue BaseService::FailedResult => e
      if product_catalog_invoice?
        result.fail_with_error!(e)
      else
        e.result
      end
    end

    private

    attr_accessor :invoice, :subscription_ids, :invoicing_reason, :recurring, :context, :invoice_subscriptions

    def product_catalog_invoice?
      return @product_catalog_invoice if defined?(@product_catalog_invoice)

      @product_catalog_invoice = invoice.product_catalog?
    end

    def billing_segment_context
      if context == :finalize
        :finalize
      else
        :draft
      end
    end

    def refresh_product_catalog_fees!
      segments_by_operation = resolve_segments_by_operation
      items = detach_draft_items
      reset_product_catalog_invoice_values!

      calculation = BillingOperations::ComputeInvoiceService.call!(
        invoice:,
        segments_by_operation:,
        context: billing_segment_context
      )
      reattach_draft_items(items) if items.any?
      calculation
    end

    def detach_draft_items
      return [] unless invoice.contract? && invoice.organization.catalog_wallets_enabled?

      items = invoice_credit_note_items.where(credit_note: {status: :draft}).order("credit_note.sequential_id", :id).to_a
      return [] if items.empty?
      return [] unless invoice.customer.catalog_wallets.tax_on_purchase.where(contract_id: invoice.contract_fees.select(:contract_id)).exists?

      # Preserve the old fees in memory while their replacement is calculated.
      invoice_credit_note_items.where(id: items.map(&:id)).update_all(fee_id: nil, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      invoice.fees.reload
      items
    end

    def reattach_draft_items(items)
      fees = invoice.fees.group_by { |fee| contract_fee_key(fee) }
      credited = Hash.new(0.to_d)
      affected_note_ids = []
      items.each do |item|
        matches = fees[contract_fee_key(item.fee)]
        if matches.nil? && removed_true_up?(item.fee, fees)
          affected_note_ids << item.credit_note_id
          item.destroy!
          next
        end

        unless matches&.one?
          result.single_validation_failure!(field: :fees, error_code: "credit_note_fee_not_matched").raise_if_error!
        end

        fee = matches.first
        # Preserve the credited share if late usage changed the fee between refreshes.
        amount = item.fee.amount_cents.zero? ? 0.to_d : item.precise_amount_cents * fee.amount_cents / item.fee.amount_cents
        previous = credited[fee.id]
        credited[fee.id] += amount
        item.update!(fee:, amount_cents: credited[fee.id].round - previous.round, precise_amount_cents: amount)
      end

      # A wallet payment already triggers recalculation at finalization.
      if affected_note_ids.any? && invoice.prepaid_credit_before_tax_amount_cents.zero?
        CreditNotes::RefreshWalletDraftsService.call!(invoice:, credit_notes: invoice.credit_notes.where(id: affected_note_ids))
      end
    end

    # Late usage can meet the minimum. Only drop the true-up if the same period still has a unique parent fee.
    def removed_true_up?(fee, fees)
      fee.true_up_parent_fee_id.present? && fees.fetch(contract_fee_key(fee, true_up: false), []).one?
    end

    def contract_fee_key(fee, true_up: fee.true_up_parent_fee_id.present?)
      [fee.contract_rate_card_id, fee.rate_card_rate_id, fee.grouped_by, true_up,
        fee.properties.values_at("from_datetime", "to_datetime", "charges_from_datetime", "charges_to_datetime")]
    end

    def refresh_subscription_fees!(refresh_data)
      reset_subscription_invoice_values!

      Invoices::CreateInvoiceSubscriptionService.call(
        invoice:,
        subscriptions: Subscription.find(subscription_ids),
        timestamp: refresh_data[:timestamp],
        invoicing_reason:,
        refresh: true
      ).raise_if_error!

      Invoices::CalculateFeesService.call(
        invoice: invoice.reload,
        recurring:,
        context:
      )
    end

    def build_subscription_refresh_data
      @subscription_ids = invoice.subscriptions.pluck(:id)
      @invoice_subscriptions = invoice.invoice_subscriptions
      # Preserve periodic billing on refresh to prevent double billing on the billing day.
      @recurring = invoice.recurring?
      @invoicing_reason = if recurring
        :subscription_periodic
      elsif invoice_subscriptions.count == 1
        invoice_subscriptions.first&.invoicing_reason&.to_sym || :upgrading
      else
        :upgrading
      end

      {
        old_fee_values: invoice_credit_note_items.map do |item|
          {credit_note_item_id: item.id, fee_amount_cents: item.fee&.amount_cents}
        end,
        credit_note_subscription_ids: invoice.credit_notes.map do |credit_note|
          {credit_note_id: credit_note.id, subscription_id: credit_note.fees.pick(:subscription_id)}
        end,
        timestamp: fetch_timestamp
      }
    end

    def refresh_subscription_credit_notes(refresh_data)
      invoice.credit_notes.each do |credit_note|
        subscription_id = refresh_data[:credit_note_subscription_ids]
          .find { |item| item[:credit_note_id] == credit_note.id }[:subscription_id]
        fee = invoice.fees.subscription.find_by(subscription_id:)
        CreditNotes::RefreshDraftService.call(
          credit_note:,
          fee:,
          old_fee_values: refresh_data[:old_fee_values]
        ).raise_if_error!
      end
    end

    def resolve_segments_by_operation
      operations = invoice.billing_operations
        .order(:target_cycle_started_at, :billing_at, :id)
        .includes(segments: [:rate_card_rate, :rate_override], contract_rate_card: [
          :organization,
          :terms,
          {product: [:billable_metric, {filters: {values: :billable_metric_filter}}]},
          {contract: :customer},
          {rate_card: {product: :billable_metric}}
        ]).load

      result.not_allowed_failure!(code: "missing_billing_operations").raise_if_error! if operations.empty?

      invoice.association(:billing_operations).target = operations.to_a if context == :finalize
      pricing_units = pricing_units_by_code(operations.map(&:contract_rate_card))
      operations.index_with do |operation|
        BillingOperations::ResolveSegmentsService.call!(operation:, pricing_units_by_code: pricing_units).billing_segments
      end
    end

    def pricing_units_by_code(contract_rate_cards)
      codes = contract_rate_cards.filter_map { it.rate_card.applied_pricing_unit_code }.uniq
      codes.any? ? invoice.organization.pricing_units.where(code: codes).index_by(&:code) : {}
    end

    def fetch_timestamp
      timestamp = invoice_subscriptions.first&.timestamp
      return timestamp if timestamp

      fee = invoice.fees.first
      # NOTE: Adding 1 second because of to_i rounding.
      return invoice.created_at + 1.second unless fee&.properties&.[]("timestamp")

      DateTime.parse(fee.properties["timestamp"])
    end

    def invoice_credit_note_items
      CreditNoteItem
        .joins(:credit_note)
        .where(credit_note: {invoice_id: invoice.id})
        .includes(:fee)
    end

    def flag_lifetime_usage_for_refresh
      LifetimeUsages::FlagRefreshFromInvoiceService.call(invoice:).raise_if_error!
    end

    def preserve_subscription_fee_creation_date
      # NOTE: In case of a refresh the same day of the termination.
      invoice.fees.update_all(created_at: invoice.created_at, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end

    def tax_error?(error)
      error&.is_a?(BaseService::UnknownTaxFailure)
    end

    def reset_subscription_invoice_values!
      invoice.credit_notes.each { |cn| cn.items.update_all(fee_id: nil, updated_at: Time.current) } # rubocop:disable Rails/SkipsModelValidations
      invoice.fees.destroy_all
      invoice_subscriptions.destroy_all
      reset_shared_invoice_values!
      invoice.credits.progressive_billing_invoice_kind.destroy_all
      invoice.progressive_billing_credit_amount_cents = 0

      invoice.save!
    end

    def reset_product_catalog_invoice_values!
      invoice.fees.destroy_all
      reset_shared_invoice_values!

      invoice.save!
    end

    def reset_shared_invoice_values!
      invoice.applied_taxes.destroy_all
      invoice.error_details.discard_all # rubocop:disable Lago/DiscardAll
      invoice.applied_invoice_custom_sections.destroy_all

      invoice.assign_attributes(
        taxes_amount_cents: 0,
        total_amount_cents: 0,
        taxes_rate: 0,
        fees_amount_cents: 0,
        sub_total_excluding_taxes_amount_cents: 0,
        sub_total_including_taxes_amount_cents: 0
      )
    end
  end
end
