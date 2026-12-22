# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    class RetaxService < BaseService
      Result = BaseResult[:tax_by_fee, :invoice_caps]

      def initialize(contract:, fee_inputs:, coverage_by_fee:, own_taxes:, timestamp: Time.current)
        @contract = contract
        @fee_inputs = fee_inputs
        @coverage_by_fee = coverage_by_fee
        @own_taxes = own_taxes
        @timestamp = timestamp
        super
      end

      def call
        result.tax_by_fee = {}.compare_by_identity

        if customer.legacy_tax_customer.present?
          covered_fees.group_by(&:invoice).each do |invoice, fees|
            copies = fees.index_with { |fee| uncovered_copy(fee) }
            taxes_result = Contracts::ApplyUsageTaxesService.call(
              contract:, fees: copies.values, issuing_date: issuing_date(invoice), reuse_tax_rates: true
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

      attr_reader :contract, :fee_inputs, :coverage_by_fee, :own_taxes, :timestamp

      delegate :customer, to: :contract

      def covered_fees
        @covered_fees ||= fee_inputs.map(&:fee).select { |fee| coverage(fee).positive? }
      end

      def coverage(fee)
        [coverage_by_fee.fetch(fee, 0), fee.sub_total_excluding_taxes_amount_cents].min
      end

      # Lago taxes are percentages of the amount, so prorating the fee's own tax equals each rate times what is left.
      def tax_on_what_is_left(fee)
        left = fee.sub_total_excluding_taxes_amount_cents - coverage(fee)

        if left.positive?
          own_taxes.fetch(fee).to_d * left / fee.sub_total_excluding_taxes_amount_cents
        else
          BigDecimal("0")
        end
      end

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
          tax_no_longer_due = fees.sum { |fee| own_taxes.fetch(fee) - result.tax_by_fee.fetch(fee) }
          [invoice, (invoice.total_amount_cents - fees.sum { |fee| coverage(fee) } - tax_no_longer_due).round]
        end
      end
    end
  end
end
