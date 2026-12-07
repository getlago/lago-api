# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    # Taxes what tax_on_purchase wallets left on each fee, for the after-tax stage. Nothing is saved.
    class RetaxService < BaseService
      Result = BaseResult[:tax_by_fee, :invoice_caps]

      def initialize(contract:, fee_inputs:, coverage_by_fee:, timestamp: Time.current, raise_transient_provider_errors: false)
        @contract = contract
        @fee_inputs = fee_inputs
        @coverage_by_fee = coverage_by_fee
        @timestamp = timestamp
        @raise_transient_provider_errors = raise_transient_provider_errors
        super
      end

      def call
        result.tax_by_fee = {}.compare_by_identity

        if customer.tax_customer.present?
          covered_fees.group_by(&:invoice).each do |invoice, fees|
            copies = fees.index_with { |fee| uncovered_copy(fee) }
            taxes_result = Contracts::ApplyUsageTaxesService.call(
              contract:, fees: copies.values, issuing_date: issuing_date(invoice), reuse_tax_rates: true,
              raise_transient_provider_errors:
            )
            return result.fail_with_error!(taxes_result.error) if taxes_result.failure?

            copies.each { |fee, copy| result.tax_by_fee[fee] = copy.taxes_precise_amount_cents }
          end
        else
          covered_fees.each { |fee| result.tax_by_fee[fee] = tax_on_what_is_left(fee) }
        end

        result.invoice_caps = invoice_caps
        result
      end

      private

      attr_reader :contract, :fee_inputs, :coverage_by_fee, :timestamp, :raise_transient_provider_errors

      delegate :customer, to: :contract

      def covered_fees
        @covered_fees ||= fee_inputs.map(&:fee).select { |fee| coverage(fee).positive? }
      end

      def coverage(fee)
        coverage_by_fee.fetch(fee, 0)
      end

      # Lago taxes are percentages of the amount, so prorating the fee's own tax equals each rate times what is left.
      def tax_on_what_is_left(fee)
        left = fee.sub_total_excluding_taxes_amount_cents - coverage(fee)

        if left.positive?
          original_tax(fee).to_d * left / fee.sub_total_excluding_taxes_amount_cents
        else
          BigDecimal("0")
        end
      end

      def original_tax(fee)
        SpendingRules::StageAmount.fee_tax(fee, booked_tax)
      end

      def booked_tax
        @booked_tax ||= SpendingRules::StageAmount.booked_tax_memo
      end

      # A new record with no applied taxes, so the provider taxes are applied to it and never saved.
      def uncovered_copy(fee)
        fee.dup.tap do |copy|
          copy.amount_cents -= coverage(fee)
          copy.precise_amount_cents -= coverage(fee)
          copy.assign_attributes(taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0, taxes_base_rate: 0)
        end
      end

      def issuing_date(invoice)
        if invoice
          invoice.issuing_date
        else
          timestamp.in_time_zone(customer.applicable_timezone).to_date
        end
      end

      def invoice_caps
        covered_fees.select(&:invoice).group_by(&:invoice).to_h do |invoice, fees|
          tax_no_longer_due = fees.sum { |fee| original_tax(fee) - result.tax_by_fee.fetch(fee) }
          [invoice, (invoice.total_amount_cents - fees.sum { |fee| coverage(fee) } - tax_no_longer_due).round]
        end
      end
    end
  end
end
