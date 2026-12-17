# frozen_string_literal: true

module BillingOperations
  class ComputeInvoiceService < BaseService
    Result = BaseResult[:invoice, :outputs]

    def initialize(invoice:, segments_by_operation:, context:)
      @invoice = invoice
      @segments_by_operation = segments_by_operation
      @context = context
      super
    end

    def call
      @outputs = {}
      metered, fixed = segments_by_operation.partition { |operation, _| operation.contract_rate_card.product.metered? }
      filtered_aggregations = event_filters(metered.flat_map(&:last))

      preload_segment_taxes unless customer_provider_taxation?
      fixed.each { |_, segments| attach_fixed_fees(segments) }
      # A consolidated invoice can span multiple operations; tier usage starts fresh for each one.
      metered.each do |operation, segments|
        attach_metered_fees(operation, segments, filtered_aggregations)
      end

      load_invoice_fees
      totals_result = compute_taxes_and_totals
      ActiveRecord::Base.transaction do
        if context == :finalize && totals_result.success?
          apply_credit_notes
          pay_with_contract_wallets
          invoice.payment_status = invoice.total_amount_cents.positive? ? :pending : :succeeded
        end
        invoice.save!
      end

      result.invoice = invoice
      result.outputs = outputs
      result
    end

    private

    attr_reader :invoice, :segments_by_operation, :context, :outputs

    def preload_segment_taxes
      segments = segments_by_operation.values.flatten
      return if segments.empty?

      rates = segments.filter_map(&:rate_card_rate)
      contracts = segments.map(&:contract)
      ActiveRecord::Associations::Preloader.new(records: rates, associations: :rate_card).call
      ActiveRecord::Associations::Preloader.new(records: contracts, associations: :catalog_plan).call

      # Metered fees fall back to the taxes of their contract's billing entity instance, not the invoice's.
      entities = [invoice.billing_entity] + contracts.map(&:applicable_billing_entity)
      sources = (rates.map(&:rate_card) + contracts.map(&:catalog_plan) + [invoice.customer] + entities).compact
      sources = sources.uniq(&:object_id)
      # Draft refresh can reuse the invoice after its tax rates or links have changed.
      sources.each do |source|
        source.association(:taxes).reset
        source.association(:applied_taxes).reset
      end
      ActiveRecord::Associations::Preloader.new(records: sources, associations: :taxes).call
    end

    # Taxes and totals read the invoice's fees. Reusing the computed instances keeps one copy of each
    # fee, and of its card, in the transaction until the batch commits.
    def load_invoice_fees
      computed = outputs.values.flatten.index_by(&:id)
      # The scope reads the database, while a loaded association can predate a draft refresh.
      scope = invoice.association(:fees).scope
      ids = scope.pluck(:id)
      missing_ids = ids - computed.keys
      others = missing_ids.empty? ? {} : scope.where(id: missing_ids).index_by(&:id)

      # A draft refresh takes no lock, so another one can delete a fee between the two reads.
      invoice.association(:fees).target = ids.filter_map { computed[it] || others[it] }
    end

    def preload_fee_taxes
      ActiveRecord::Associations::Preloader.new(
        records: invoice.fees.to_a,
        associations: [:applied_taxes, :contract_rate_card, {rate_card_rate: {rate_card: :taxes}, billing_entity: :taxes}]
      ).call
    end

    def attach_fixed_fees(segments)
      segments.each do |segment|
        fees = compute_fixed_fees(segment)
        fees.each do |fee|
          fee.invoice = invoice
          fee.billing_entity = invoice.billing_entity
          # Load while the fee is new so the tax guard need not query after the insert.
          fee.applied_taxes.load
          fee.save!
          apply_taxes(fee, segment)
        end
        outputs[segment] = fees
      end
    end

    def attach_metered_fees(operation, segments, filtered_aggregations)
      cycle_usage_tracker = BillingSegments::BuildCycleUsageTrackerService.call!(segments:, obligation: operation).cycle_usage_tracker
      segments.each do |segment|
        fees = compute_metered_fees(segment, filtered_aggregations, cycle_usage_tracker, operation)
        outputs[segment] = fees
      end
    end

    def compute_fixed_fees(segment)
      fee_result = BillingOperations::Fees::ComputeService.call!(billing_segment: segment)
      [fee_result.fee, fee_result.true_up_fee].compact
    end

    def compute_metered_fees(segment, filtered_aggregations, cycle_usage_tracker, operation)
      fees_result = ::Fees::ChargeService.call!(
        invoice:,
        cycle_usage_tracker:,
        metered_item: build_metered_item(segment, operation),
        billing_context: Billing::Context.for_contract_rate_card(segment.contract_rate_card),
        options: ::Fees::ChargeService::Options.new(
          context: charge_service_context(segment),
          skip_adjusted_fees: true
        ),
        filtered_aggregations: filtered_aggregations[segment.target_key]&.keys || []
      )

      fees_result.fees.each do |fee|
        # A fee the charge service has just created has no applied taxes: the tax guard need not query.
        fee.association(:applied_taxes).target = [] if fee.previously_new_record? && !fee.association(:applied_taxes).loaded?
        apply_taxes(fee, segment)
      end
      fees_result.fees
    end

    def apply_taxes(fee, segment)
      return if customer_provider_taxation?

      ::Fees::ApplyTaxesService.call!(
        fee:,
        customer: invoice.customer,
        plan: segment.contract.catalog_plan
      )
      fee.save! if fee.changed_for_autosave?
    end

    def compute_taxes_and_totals
      invoice.fees_amount_cents = invoice.fees.sum(:amount_cents)
      invoice.sub_total_excluding_taxes_amount_cents = invoice.fees_amount_cents

      # Provider-linked invoices can still fall back to local taxes based on the current fees.
      unless customer_provider_taxation? && invoice.should_apply_provider_tax?
        preload_segment_taxes if customer_provider_taxation?
        preload_fee_taxes
      end

      totals_result = Invoices::ComputeTaxesAndTotalsService.call(invoice:, finalizing: context == :finalize)
      if totals_result.failure? && !totals_result.error.is_a?(BaseService::UnknownTaxFailure)
        totals_result.raise_if_error!
      end

      totals_result
    end

    def apply_credit_notes
      credit_result = Credits::CreditNoteService.call!(invoice:)
      invoice.total_amount_cents -= Array(credit_result.credits).sum(&:amount_cents)
    end

    # After the credit notes, as v1 applies prepaid credit after them.
    def pay_with_contract_wallets
      paid = CatalogWallets::PayInvoiceService.call!(
        invoice:, tax_application: CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption]
      )
      invoice.total_amount_cents -= paid.prepaid_credit_amount_cents
    end

    def customer_provider_taxation?
      return @customer_provider_taxation if defined?(@customer_provider_taxation)

      @customer_provider_taxation = invoice.customer.tax_customer.present?
    end

    def build_metered_item(segment, operation)
      max_timestamp = if segment.recurring_advance_invoiceable?
        ::BillingSegment.inclusive_end(segment.started_at)
      end

      ::Fees::ChargeService::MeteredItem.from_billing_segment(
        billing_segment: segment, max_timestamp:, cycle_coverage_window: operation.cycle_coverage_window,
        cycle_duration_in_days: operation.cycle_duration_in_days
      )
    end

    def charge_service_context(segment)
      if segment.recurring_advance_invoiceable?
        :advance_renewal
      else
        context
      end
    end

    def event_filters(metered_segments)
      return {} if metered_segments.empty?

      Events::BillingPeriodFilterService.for_billing_segments!(
        billing_segments: metered_segments, with_last_seen_at: false
      ).filter_targets
    end
  end
end
