# frozen_string_literal: true

module Fees
  class ApplyProviderTaxesToStandaloneFeesService < BaseService
    Result = BaseResult

    # estimate: the fees are only priced, so the provider gets a draft call that records no transaction.
    def initialize(customer:, fees:, currency:, estimate: false)
      @customer = customer
      @fees = fees
      @currency = currency
      @estimate = estimate

      super
    end

    def call
      taxes_result = if estimate
        draft_taxes
      else
        Integrations::Aggregator::Taxes::Invoices::CreateService.call(invoice: fake_invoice, fees:)
      end
      return result unless taxes_result&.success?

      fees.each do |fee|
        Fees::ApplyProviderTaxesService.call!(fee:, fee_taxes: fee_taxes(fee, taxes_result.fees))
      end

      result
    end

    private

    attr_reader :customer, :fees, :currency, :estimate

    FakeInvoice = Data.define(:id, :issuing_date, :currency, :customer, :billing_entity) do
      # CreateDraftService reads it before it sends a tax error webhook.
      def credit_purchase?
        false
      end
    end

    # NOTE: The draft call raises on a provider server error, where the finalized call fails its
    #       result. An estimate answers without provider taxes rather than with a server error.
    def draft_taxes
      Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(
        invoice: fake_invoice, fees:, reuse_tax_rates: false
      )
    rescue Integrations::Aggregator::ServerError
      nil
    end

    # NOTE: Fees of a charge split by filters share one item_id when they are not persisted,
    #       since it falls back to the billable metric. item_key stays unique either way.
    def fee_taxes(fee, provider_taxes)
      provider_taxes.find { |item| item.item_key == fee.item_key } ||
        provider_taxes.find { |item| item.item_id == (fee.id || fee.item_id) }
    end

    def fake_invoice
      FakeInvoice.new(
        id: SecureRandom.uuid,
        issuing_date: Time.current.in_time_zone(customer.applicable_timezone).to_date,
        currency:,
        customer:,
        billing_entity: customer.billing_entity
      )
    end
  end
end
