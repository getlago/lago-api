# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    class BuildFeeInputsService < BaseService
      Result = BaseResult[:fee_inputs]

      def initialize(contract:, timestamp: Time.current)
        @contract = contract
        @timestamp = timestamp
        super
      end

      def call
        usage = Contracts::CurrentUsageService.call(
          contract:, timestamp:, apply_taxes: true, use_usage_buckets: true, reuse_tax_rates: true, arrears_only: true,
          rescue_tax_provider_errors: false
        )
        return result.fail_with_error!(usage.error) if usage.failure?

        result.fee_inputs = open_window_inputs(usage.rate_card_usages) + draft_inputs
        result
      end

      private

      attr_reader :contract, :timestamp

      def open_window_inputs(rate_card_usages)
        rate_card_usages.flat_map do |usage|
          usage.fees.map { |fee| SpendingRules::FeeInput.new(fee:, window_started_at: usage.obligation.coverage_started_at) }
        end
      end

      def draft_inputs
        draft_fees.map { |fee| SpendingRules::FeeInput.from_invoiced_fee(fee) }
      end

      def draft_fees
        draft_invoice_ids = Invoice.draft
          .where(organization_id: contract.organization_id, customer_id: contract.customer_id)
          .where.not(invoice_type: :credit_purchase)
          .where.not(total_amount_cents: 0)
          .select(:id)

        Fee
          .where(organization_id: contract.organization_id, contract_id: contract.id, invoice_id: draft_invoice_ids)
          .includes(:invoice, contract_rate_card: {rate_card: :product})
          .to_a
      end
    end
  end
end
