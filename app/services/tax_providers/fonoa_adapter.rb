# frozen_string_literal: true

module TaxProviders
  class FonoaAdapter
    # reuse_tax_rates: is ignored: Fonoa is never estimated from the rates of an earlier answer.
    # usage: the subscription or contract whose current usage the invoice carries. Its description
    # names the subscription or the contract instead of an invoice.
    def draft(invoice:, fees: nil, reuse_tax_rates: false, usage: nil)
      Integrations::Fonoa::Taxes::CalculateService.call(invoice:, fees: fees || invoice.fees, **usage_options(invoice, usage))
    end

    private

    def usage_options(invoice, usage)
      case usage
      when nil
        {}
      when Contract
        # The draft invoice of a contract is already dated on the usage timestamp, in the customer timezone.
        {description: "lago_contract_usage:#{usage.external_id}"}
      else
        # A subscription usage invoice is dated at the end of the period: its usage is taxed with today's rules.
        {issuing_date: Time.current.in_time_zone(invoice.customer.applicable_timezone).to_date, description: "lago_usage:#{usage.external_id}"}
      end
    end
  end
end
