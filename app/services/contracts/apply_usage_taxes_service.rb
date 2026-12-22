# frozen_string_literal: true

module Contracts
  class ApplyUsageTaxesService < BaseService
    Result = BaseResult

    def initialize(contract:, fees:, issuing_date:, reuse_tax_rates: false)
      @contract = contract
      @fees = fees
      @issuing_date = issuing_date
      @reuse_tax_rates = reuse_tax_rates
      super
    end

    def call
      if customer_provider_taxation?
        taxes_result = apply_provider_taxes(fees.select(&:taxable?))
        if taxes_result.success?
          result
        else
          # The taxes failed upstream (a provider refusal, or an error of the integration relaying it), which the
          # request cannot fix. Its code may be the provider's, the integration's or a Lago fallback, so it is not sent.
          result.third_party_failure!(third_party: tax_provider, error_code: nil, error_message: taxes_result.error.message)
        end
      else
        preload_local_taxes
        fees.each { |fee| Fees::ApplyTaxesService.call!(fee:, customer:, contract:, plan: contract.synced_plan) }
        result
      end
    end

    private

    attr_reader :contract, :fees, :issuing_date, :reuse_tax_rates

    delegate :customer, to: :contract

    def customer_provider_taxation?
      customer.legacy_tax_customer.present?
    end

    def preload_local_taxes
      ActiveRecord::Associations::Preloader.new(records: fees, associations: {rate_card_rate: {rate_card: :taxes}}).call
      contract.taxes.load
      contract.synced_plan&.taxes&.load
      customer.taxes.load

      billing_entity = contract.applicable_billing_entity
      billing_entity.taxes.load
      # Usage fees carry the contract's billing entity, while a fixed card's are built without one, as the invoice sets it.
      fees.each { |fee| fee.billing_entity = billing_entity }
    end

    # A customer linked to a tax provider is taxed by the provider alone, never by local taxes.
    def apply_provider_taxes(taxable_fees)
      taxes_result = Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(invoice: draft_invoice, fees: taxable_fees, reuse_tax_rates:)
      return taxes_result if taxes_result.failure? || taxable_fees.empty?

      taxes_by_key = Integrations::Aggregator::Taxes::TaxResult.index_first_by(taxes_result.fees, key: :item_key)

      taxable_fees.each do |fee|
        Fees::ApplyProviderTaxesService.call!(fee:, fee_taxes: taxes_by_key[fee.item_key])
      end

      taxes_result
    end

    def tax_provider
      customer.legacy_tax_customer.integration.provider_key
    end

    # Never saved: it only carries what the provider prices a draft with.
    def draft_invoice
      Invoice.new(
        organization: contract.organization,
        billing_entity: contract.applicable_billing_entity,
        customer:,
        currency: contract.currency,
        issuing_date:
      )
    end
  end
end
