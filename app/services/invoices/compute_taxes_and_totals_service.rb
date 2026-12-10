# frozen_string_literal: true

module Invoices
  class ComputeTaxesAndTotalsService < BaseService
    Result = BaseResult[:invoice, :non_invoiceable_fees]

    def initialize(invoice:, finalizing: true)
      @invoice = invoice
      @finalizing = finalizing

      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice

      # Tax provider takes precedence - VIES is irrelevant for these customers
      if customer_provider_taxation? && invoice.should_apply_provider_tax?
        if finalizing && invoice.contract? && paid_in_full_before_tax?
          Invoices::ComputeAmountsFromFees.call!(invoice:, provider_taxes: [])
          invoice.tax_status = :succeeded
          result.invoice = invoice
          return result
        end

        set_pending_tax_status!
        after_commit { Invoices::ProviderTaxes::PullTaxesAndApplyJob.perform_later(invoice:) }
        return result.unknown_tax_failure!(code: "tax_error", message: "unknown taxes")
      end

      vies_result = Invoices::EnsureCompletedViesCheckService.call(invoice:, finalizing:)
      return vies_result if vies_result.failure?

      # Both periodic and instant contract fees are taxed once, after the wallet payment.
      Credits::ApplyWalletsService.call!(invoice:, before_tax: true) if finalizing && invoice.contract?
      Invoices::ComputeAmountsFromFees.call!(invoice:)

      result.invoice = invoice
      result
    end

    private

    attr_reader :invoice, :finalizing

    def paid_in_full_before_tax?
      payment = Credits::ApplyWalletsService.call!(invoice:, before_tax: true, full_coverage_only: true)
      payment.prepaid_credit_amount_cents.positive?
    end

    def set_pending_tax_status!
      invoice.status = (invoice.subscription_gated? ? :open : :pending) if finalizing
      invoice.tax_status = :pending
      invoice.save!
    end

    def customer_provider_taxation?
      @customer_provider_taxation ||= invoice.tax_integration_customer
    end
  end
end
