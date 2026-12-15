# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The one question both the arming refresh and the plan ask of a (subscription, period, metric): can a
    # run plan it? Answers with what the plan needs (the subscription, the metric, the charge and the bounds
    # of the period), or the first reason it cannot, so a refresh never arms a run that the plan skips.
    class Guard < BaseService
      Result = BaseResult[:subscription, :billable_metric, :charge, :bounds, :draft_invoice_id, :skip]

      # subscription: when the caller already holds it. period_cache: shared by the calls of one caller, so the
      # part that depends on the subscription and the period only is looked up once for all its metrics.
      def initialize(customer:, subscription_id:, period_start:, billable_metric_id:, several_active:, subscription: nil, period_cache: {})
        @customer = customer
        @subscription = subscription
        @period_cache = period_cache
        @subscription_id = subscription_id
        @period_start = period_start
        @billable_metric_id = billable_metric_id
        @several_active = several_active

        super
      end

      def call
        result.subscription = subscription || customer.subscriptions.find_by(id: subscription_id)
        return refuse(:subscription_not_found, {}) unless result.subscription

        result.billable_metric = customer.organization.billable_metrics.find_by(id: billable_metric_id)
        return refuse(:billable_metric_not_found, {}) unless result.billable_metric

        check = ChargeCheck.call!(subscription: result.subscription, billable_metric: result.billable_metric)
        result.charge = check.charge
        charge_id = check.charge&.id || check.skip[:charge_id]

        return refuse(:several_subscriptions, {charge_id:}) if several_active
        return refuse(check.skip[:reason], check.skip.except(:reason)) if check.skip

        check_period(charge_id)
        result
      end

      private

      attr_reader :customer, :subscription, :period_cache, :subscription_id, :period_start, :billable_metric_id, :several_active

      def check_period(charge_id)
        outcome = (period_cache[[subscription_id, period_start]] ||= look_up_period)
        result.bounds = outcome[:bounds]
        result.draft_invoice_id = outcome[:draft_invoice_id]
        skip = outcome[:skip]

        refuse(skip[:reason], {charge_id:, **skip.except(:reason)}) if skip
      end

      def look_up_period
        started = Time.zone.parse(period_start)
        subscription = result.subscription
        dates = Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true)

        draft = nil

        if dates.charges_from_datetime && dates.charges_from_datetime.to_i == started.to_i
          bounds = [dates.charges_from_datetime, dates.charges_to_datetime]
        else
          draft = InvoiceSubscription
            .joins(:invoice)
            .merge(Invoice.draft)
            .where(subscription:, charges_from_datetime: started...(started + 1.second))
            .first

          return {bounds: nil, skip: {reason: :period_not_open}} unless draft
          return {bounds: nil, skip: {reason: :draft_with_coupons, invoice_id: draft.invoice_id}} if draft.invoice.coupons_amount_cents.positive?

          bounds = [draft.charges_from_datetime, draft.charges_to_datetime]
        end

        progressive = progressive_invoice(bounds.first)

        {bounds:, draft_invoice_id: draft&.invoice_id, skip: progressive && {reason: :progressive_invoice_in_period, invoice_id: progressive.id}}
      end

      # A progressive billing invoice (usage threshold or wallet expiration) is built with the boundaries of
      # the whole open period, so the events it billed cannot be told apart by time, and the split after
      # it is not proved to hold the share of the code. Failed ones count: the allocator nets them too.
      def progressive_invoice(from)
        InvoiceSubscription
          .joins(:invoice)
          .merge(Invoice.where(status: %i[finalized failed]).progressive_billing)
          .where(subscription: result.subscription, charges_from_datetime: from...(from + 1.second))
          .first&.invoice
      end

      def refuse(reason, context)
        result.skip = {reason:, subscription_id:, period_start:, billable_metric_id:, **context}
        result
      end
    end
  end
end
