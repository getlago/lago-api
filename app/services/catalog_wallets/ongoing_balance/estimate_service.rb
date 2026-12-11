# frozen_string_literal: true

module CatalogWallets
  module OngoingBalance
    # What each live wallet of the contract will pay for the fee inputs. Takes no lock and writes nothing:
    # the refresh reads the balances under the lock.
    class EstimateService < BaseService
      Result = BaseResult[:estimates]

      TAX_ON_PURCHASE = CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_purchase]
      TAX_ON_CONSUMPTION = CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption]

      def initialize(contract:, fee_inputs:, timestamp: Time.current)
        @contract = contract
        @fee_inputs = fee_inputs
        @timestamp = timestamp
        super
      end

      def call
        before = run_stage(TAX_ON_PURCHASE) if wallets.any?(&:tax_on_purchase?)
        coverage_by_fee = coverage(before)

        if wallets.any?(&:tax_on_consumption?)
          retax = RetaxService.call(contract:, fee_inputs:, coverage_by_fee:, timestamp:) if coverage_by_fee.values.any?(&:positive?)
          return result.fail_with_error!(retax.error) if retax&.failure?

          after = run_stage(
            TAX_ON_CONSUMPTION,
            coverage_by_fee:, tax_by_fee: own_taxes.merge(retax&.tax_by_fee || {}), invoice_caps: retax&.invoice_caps || {}
          )
        end

        estimates = wallets.to_h { [it.id, 0] }
        [before, after].compact.each { |stage| add_spends(estimates, stage) }
        add_shortfalls(estimates, before, after)

        result.estimates = estimates
        result
      end

      private

      attr_reader :contract, :fee_inputs, :timestamp

      def wallets
        @wallets ||= CatalogWallet
          .where(organization_id: contract.organization_id, contract_id: contract.id)
          .not_terminated
          .in_spending_order
          .includes(:selectors, :contract)
          .to_a
      end

      def absorbing_wallet_ids
        @absorbing_wallet_ids ||= CatalogWalletCreditAllocation
          .where(organization_id: contract.organization_id, catalog_wallet_id: wallets.map(&:id), trigger: :ongoing_balance)
          .pluck(:catalog_wallet_id)
      end

      def run_stage(tax_application, **stage_amounts)
        SpendingRules::ComputeService.call!(fee_inputs:, tax_application:, absorbing_wallet_ids:, **stage_amounts)
      end

      # As v1's ongoing balance, never a draft's booked split: its leftover cent follows the fees'
      # creation order, which a draft refresh changes.
      def own_taxes
        fee_inputs.each_with_object({}.compare_by_identity) { |input, taxes| taxes[input.fee] = input.fee.taxes_amount_cents }
      end

      def coverage(before)
        paid = if before
          before.wallet_spends.flat_map(&:consumptions).map { [it[:fee], it[:credit_amount_cents]] } +
            before.absorptions.map { [it.fee, it.amount_cents] }
        else
          []
        end

        paid.each_with_object({}.compare_by_identity) { |(fee, cents), coverage| coverage[fee] = coverage.fetch(fee, 0) + cents }
      end

      # A wallet created after the wallets were read is left for the next refresh.
      def add_spends(estimates, stage)
        (stage.wallet_spends + stage.absorptions).each do |spend|
          next unless estimates.key?(spend.wallet.id)

          estimates[spend.wallet.id] += spend.amount_cents
        end
      end

      # The last wallet covering a fee takes what no wallet paid, in its own stage: a tax_on_purchase
      # receiver means no tax_on_consumption wallet covers the fee.
      def add_shortfalls(estimates, before, after)
        fee_inputs.each do |input|
          receiver = wallets.rfind { SpendingRules::EntryEligibility.covers?(it, input) }
          next unless receiver

          stage = receiver.tax_on_purchase? ? before : after
          estimates[receiver.id] += stage.unpaid_amount_cents.fetch(input.fee, 0)
        end
      end
    end
  end
end
