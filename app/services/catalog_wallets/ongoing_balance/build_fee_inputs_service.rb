# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    # The fees a contract's wallets may pay: the open window's arrears cards and the contract's drafts,
    # each with the window end the period rule and FeeOrder read.
    class BuildFeeInputsService < BaseService
      Result = BaseResult[:fee_inputs]

      def initialize(contract:, timestamp: Time.current, raise_transient_provider_errors: false)
        @contract = contract
        @timestamp = timestamp
        @raise_transient_provider_errors = raise_transient_provider_errors
        super
      end

      def call
        usage = Contracts::CurrentUsageService.call(
          contract:, timestamp:, apply_taxes: true, reuse_tax_rates: true, arrears_only: true, raise_transient_provider_errors:
        )
        return result.fail_with_error!(usage.error) if usage.failure?

        result.fee_inputs = open_window_inputs(usage.rate_card_usages) + draft_inputs
        result
      end

      private

      attr_reader :contract, :timestamp, :raise_transient_provider_errors

      def open_window_inputs(rate_card_usages)
        rate_card_usages.flat_map do |usage|
          usage.fees.map { |fee| fee_input(fee, usage.obligation) }
        end
      end

      def draft_inputs
        fees = draft_fees
        operations = BillingOperation
          .where(organization_id: contract.organization_id, invoice_id: fees.map(&:invoice_id).uniq)
          .group_by { |operation| [operation.invoice_id, operation.contract_rate_card_id] }

        fees.filter_map do |fee|
          operation = covering_operation(fee, operations)
          operation && fee_input(fee, operation)
        end
      end

      def draft_fees
        draft_invoice_ids = Invoice.draft
          .where(organization_id: contract.organization_id, customer_id: contract.customer_id)
          .where.not(invoice_type: :credit_purchase)
          .where.not(total_amount_cents: 0)
          .select(:id)

        Fee
          .where(organization_id: contract.organization_id, contract_id: contract.id, invoice_id: draft_invoice_ids)
          .includes(invoice: :fees, contract_rate_card: {rate_card: :product})
          .to_a
      end

      # One invoice can hold several operations for a card, so the fee's segment start picks one.
      def covering_operation(fee, operations)
        from = Time.zone.parse(fee.properties["from_datetime"].to_s)

        operations.fetch([fee.invoice_id, fee.contract_rate_card_id], []).find do |operation|
          operation.coverage_started_at <= from && from < operation.coverage_ended_at
        end
      end

      def fee_input(fee, window)
        SpendingRules::FeeInput.new(
          fee:, window_started_at: window.coverage_started_at, window_ended_at: window.coverage_ended_at, ranking_amount: BigDecimal(0)
        )
      end
    end
  end
end
