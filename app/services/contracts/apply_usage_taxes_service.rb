# frozen_string_literal: true

module Contracts
  # Taxes a contract's unsaved usage fees in memory, through the customer's tax provider or the local taxes.
  class ApplyUsageTaxesService < BaseService
    Result = BaseResult

    def initialize(contract:, fees:, issuing_date:, reuse_tax_rates: false, raise_transient_provider_errors: false)
      @contract = contract
      @fees = fees
      @issuing_date = issuing_date
      @reuse_tax_rates = reuse_tax_rates
      @raise_transient_provider_errors = raise_transient_provider_errors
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
        fees.each { |fee| Fees::ApplyTaxesService.call!(fee:, customer:) }
        result
      end
    rescue BaseService::ThrottlingError => error
      result.too_many_provider_requests_failure!(provider_name: error.provider_name, error:)
    rescue Integrations::Aggregator::RequestLimitError => error
      result.too_many_provider_requests_failure!(provider_name: tax_provider, error:)
    # Transient errors a request cannot wait for, but a background caller may retry.
    rescue *Integrations::Aggregator::BaseService.retryable_errors => error
      if raise_transient_provider_errors
        raise
      else
        result.third_party_failure!(third_party: tax_provider, error_code: nil, error_message: error.message)
      end
    end

    private

    attr_reader :contract, :fees, :issuing_date, :reuse_tax_rates, :raise_transient_provider_errors

    delegate :customer, to: :contract

    def customer_provider_taxation?
      customer.tax_customer.present?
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
      customer.tax_customer.integration.provider_key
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
