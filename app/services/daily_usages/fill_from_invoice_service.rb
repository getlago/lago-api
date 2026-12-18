# frozen_string_literal: true

module DailyUsages
  class FillFromInvoiceService < BaseService
    Usage = Struct.new(:from_datetime, :to_datetime, :issuing_date, :currency, :amount_cents, :total_amount_cents, :taxes_amount_cents, :fees)

    Result = BaseResult[:daily_usages]

    def initialize(invoice:, subscriptions:)
      @invoice = invoice
      @subscriptions = subscriptions

      super
    end

    def call
      result.daily_usages = []

      invoice.invoice_subscriptions.each do |invoice_subscription|
        subscription = subscriptions.find { |s| s.id == invoice_subscription.subscription_id }
        next if subscription.blank?
        next unless charge_boundaries_valid?(invoice_subscription)
        next if existing_daily_usage(invoice_subscription).present?

        usage = invoice_usage(subscription, invoice_subscription)
        if usage.fees.any?
          daily_usage = DailyUsage.new(
            organization: invoice.organization,
            customer: invoice.customer,
            subscription: subscription,
            external_subscription_id: subscription.external_id,
            usage: ::V1::Customers::UsageSerializer.new(usage, includes: %i[charges_usage]).serialize,
            from_datetime: invoice_subscription.charges_from_datetime.change(usec: 0),
            to_datetime: invoice_subscription.charges_to_datetime.change(usec: 0),
            refreshed_at: invoice_subscription.timestamp,
            usage_date: usage_date(invoice_subscription)
          )

          daily_usage.usage_diff = diff_usage(daily_usage)
          daily_usage.save!

          result.daily_usages << daily_usage
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :invoice, :subscriptions

    def invoice_usage(subscription, invoice_subscription)
      charge_ids = renewed_charge_ids(subscription, invoice_subscription)

      billed_fees = in_advance_fees(subscription, invoice_subscription) +
        invoice.fees.charge.select { |f| f.subscription_id == subscription.id }

      # NOTE: As for the other days, amounts are summed before the empty fees are left out.
      all_fees = billed_fees.reject { |f| charge_ids.include?(f.charge_id) } +
        renewed_charges_fees(subscription, invoice_subscription, charge_ids)
      fees = all_fees.select(&:non_zero?)

      amount_cents = all_fees.sum(&:amount_cents)
      taxes_amount_cents = all_fees.sum(&:taxes_amount_cents)
      total_amount_cents = amount_cents + taxes_amount_cents

      Usage.new(
        from_datetime: invoice_subscription.charges_from_datetime.change(usec: 0),
        to_datetime: invoice_subscription.charges_to_datetime.change(usec: 0),
        issuing_date: invoice.issuing_date.iso8601,
        currency: invoice.currency,
        amount_cents:,
        total_amount_cents:,
        taxes_amount_cents:,
        fees:
      )
    end

    # NOTE: Units of a recurring charge paid in advance are billed when they are added, then all of them
    #       again at each renewal. The fees of a renewal invoice cannot tell the usage of the closed period:
    #       added units are in both, and the renewed ones are priced for the next period.
    def renewed_charge_ids(subscription, invoice_subscription)
      return [] unless invoice_subscription.subscription_periodic?

      subscription.plan.charges.pay_in_advance
        .joins(:billable_metric)
        .where(billable_metrics: {recurring: true})
        .ids
    end

    # NOTE: Same computation as the other days of the period. The cache is skipped as it follows the current period.
    def renewed_charges_fees(subscription, invoice_subscription, charge_ids)
      return [] if charge_ids.empty?

      Invoices::CustomerUsageService.call!(
        customer: invoice.customer,
        subscription:,
        timestamp: invoice_subscription.charges_to_datetime,
        apply_taxes: false,
        with_cache: false,
        usage_filters: UsageFilters.new(filter_by_charge_id: charge_ids)
      ).usage.fees
    end

    def in_advance_fees(subscription, invoice_subscription)
      Fee.charge.where(
        subscription_id: subscription.id
      ).where.not(
        pay_in_advance_event_transaction_id: nil
      ).where(
        pay_in_advance: true
      ).where(
        "(properties->>'charges_from_datetime')::timestamptz = ?", invoice_subscription.charges_from_datetime&.iso8601(3)
      ).where(
        "(properties->>'charges_to_datetime')::timestamptz = ?", invoice_subscription.charges_to_datetime&.iso8601(3)
      )
    end

    def diff_usage(daily_usage)
      DailyUsages::ComputeDiffService.call!(daily_usage:).usage_diff
    end

    def existing_daily_usage(invoice_subscription)
      DailyUsage.find_by(
        from_datetime: invoice_subscription.charges_from_datetime.change(usec: 0),
        to_datetime: invoice_subscription.charges_to_datetime.change(usec: 0),
        usage_date: usage_date(invoice_subscription),
        subscription_id: invoice_subscription.subscription_id
      )
    end

    def charge_boundaries_valid?(invoice_subscription)
      return false if invoice_subscription.charges_from_datetime.nil?
      return false if invoice_subscription.charges_to_datetime.nil?

      invoice_subscription.charges_from_datetime <= invoice_subscription.charges_to_datetime
    end

    def usage_date(invoice_subscription)
      invoice_subscription.charges_to_datetime.in_time_zone(invoice.customer.applicable_timezone).to_date
    end
  end
end
