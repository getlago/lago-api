# frozen_string_literal: true

module BillingOperations
  class ComputeInvoiceService < BaseService
    Result = BaseResult[:invoice, :outputs]

    def initialize(invoice:, billing_segments:, context:, coverage_by_segment: {}.compare_by_identity)
      @invoice = invoice
      @billing_segments = billing_segments
      @context = context
      @coverage_by_segment = coverage_by_segment
      super
    end

    def call
      @outputs = {}
      grouped = billing_segments.group_by { |segment| segment.contract_rate_card.product.product_type }
      metered_segments = grouped[Product::PRODUCT_TYPES[:metered]] || []
      fixed_segments = grouped[Product::PRODUCT_TYPES[:fixed]] || []
      filtered_aggregations = event_filters(metered_segments)

      preload_segment_taxes unless customer_provider_taxation?
      attach_fixed_fees(fixed_segments)
      attach_metered_fees(metered_segments, filtered_aggregations)

      invoice.fees.reload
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

    attr_reader :invoice, :billing_segments, :context, :coverage_by_segment, :outputs

    def preload_segment_taxes
      return if billing_segments.empty?

      rates = billing_segments.filter_map(&:rate_card_rate)
      contracts = billing_segments.map(&:contract)
      ActiveRecord::Associations::Preloader.new(records: rates, associations: :rate_card).call
      ActiveRecord::Associations::Preloader.new(records: contracts, associations: :catalog_plan).call

      sources = (rates.map(&:rate_card) + contracts.map(&:catalog_plan) + [invoice.customer, invoice.billing_entity]).compact
      sources = sources.uniq(&:object_id)
      # Draft refresh can reuse the invoice after its tax rates or links have changed.
      sources.each do |source|
        source.association(:taxes).reset
        source.association(:applied_taxes).reset
      end
      ActiveRecord::Associations::Preloader.new(records: sources, associations: :taxes).call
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

    def attach_metered_fees(segments, filtered_aggregations)
      segments.each do |segment|
        fees = compute_metered_fees(segment, filtered_aggregations)
        outputs[segment] = fees
      end
    end

    def compute_fixed_fees(segment)
      fee_result = BillingOperations::Fees::ComputeService.call!(billing_segment: segment)
      [fee_result.fee, fee_result.true_up_fee].compact
    end

    def compute_metered_fees(segment, filtered_aggregations)
      fees_result = ::Fees::ChargeService.call!(
        invoice:,
        metered_item: build_metered_item(segment),
        billing_context: Billing::Context.from(contract: segment.contract),
        options: ::Fees::ChargeService::Options.new(
          context: charge_service_context(segment),
          skip_adjusted_fees: true
        ),
        filtered_aggregations: filtered_aggregations[segment.target_key]&.keys || []
      )

      fees_result.fees.each do |fee|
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
      fee.save!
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

    # Fees are read again after the credit notes, which write each fee's share on records of their own.
    def pay_with_contract_wallets
      windows = fee_windows
      fee_inputs = invoice.fees.reload.filter_map do |fee|
        started_at, ended_at = windows[fee.id]
        next unless ended_at

        CatalogWallets::SpendingRules::FeeInput.new(
          fee:, window_started_at: started_at, window_ended_at: ended_at, ranking_amount: BigDecimal(0)
        )
      end

      CatalogWallets::PayInvoiceAfterTaxService.call!(invoice:, fee_inputs:)
    end

    def fee_windows
      outputs.each_with_object({}) do |(segment, fees), windows|
        coverage = coverage_by_segment[segment]
        fees.each { |fee| windows[fee.id] = coverage } if coverage
      end
    end

    def customer_provider_taxation?
      return @customer_provider_taxation if defined?(@customer_provider_taxation)

      @customer_provider_taxation = invoice.customer.tax_customer.present?
    end

    def build_metered_item(segment)
      max_timestamp = if segment.recurring_advance_invoiceable?
        ::BillingSegment.inclusive_end(segment.started_at)
      end

      ::Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: segment, max_timestamp:)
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
