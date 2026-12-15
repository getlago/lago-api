# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The one question both the arming refresh and the plan ask of a (subscription, period, metric): can a
    # run plan it? Answers with what the plan needs (the subscription, the metric, the charge and the bounds
    # of the period), or the first reason it cannot, so a refresh never arms a run that the plan skips.
    class Guard < BaseService
      Result = BaseResult[:subscription, :billable_metric, :charge, :bounds, :draft_invoice_id, :cut, :skip]

      # What a wallet-expiration invoice of a period billed: per fee (charge, charge filter, wallet code),
      # the time cut, the ingestion cut and the units it billed.
      Cut = Data.define(:invoice_id, :groups)
      CutGroup = Data.define(:charge_id, :charge_filter_id, :code, :time_cut, :ingestion_cut, :units)
      PeriodCheck = Data.define(:skip, :cut)

      # Whether the progressive billing invoices of a period let it be planned: the skip, or the cut of the
      # latest wallet-expiration invoice (nil when there is none). Public, so a writer can run it again
      # inside its own lock right before writing, and drop the moves an invoice finalized since has billed.
      def self.period_check(subscription:, charges_from_datetime:)
        from = charges_from_datetime
        invoices = Invoice
          .where(status: %i[finalized failed])
          .progressive_billing
          .joins(:invoice_subscriptions)
          .merge(InvoiceSubscription.where(subscription:, charges_from_datetime: from...(from + 1.second)))
          .order("invoices.created_at")
          .to_a
        # A usage-threshold invoice's fees carry the period end, so no cut tells what it billed.
        threshold = invoices.reject(&:triggered_by_wallet_expiration?).first
        return PeriodCheck.new(skip: {reason: :progressive_invoice_in_period, invoice_id: threshold.id}, cut: nil) if threshold

        expiration = invoices.last
        return PeriodCheck.new(skip: nil, cut: nil) unless expiration

        cut = cut_of(expiration, subscription)
        return PeriodCheck.new(skip: {reason: :billed_set_not_provable, invoice_id: expiration.id}, cut: nil) unless cut

        PeriodCheck.new(skip: nil, cut:)
      end

      def self.cut_of(invoice, subscription)
        fees = invoice.fees.charge.where(subscription:).to_a
        return if fees.empty?

        times = fees.map { |fee| [fee.properties["charges_to_datetime"], fee.properties["timestamp"]] }
        return if times.flatten.any?(&:blank?)

        groups = fees.group_by { [it.charge_id, it.charge_filter_id, it.grouped_by["target_wallet_code"]] }.map do |(charge_id, charge_filter_id, code), group|
          CutGroup.new(
            charge_id:, charge_filter_id:, code:,
            time_cut: Time.zone.parse(group.first.properties["charges_to_datetime"]),
            ingestion_cut: Time.zone.parse(group.first.properties["timestamp"]),
            units: group.sum(&:units)
          )
        end

        Cut.new(invoice_id: invoice.id, groups:)
      end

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
        result.cut = outcome[:cut]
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
          return {bounds: nil, skip: {reason: :active_coupon_in_open_period}} if customer.applied_coupons.active.exists?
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

        check = self.class.period_check(subscription:, charges_from_datetime: bounds.first)

        {bounds:, draft_invoice_id: draft&.invoice_id, cut: check.cut, skip: check.skip}
      end

      def refuse(reason, context)
        result.skip = {reason:, subscription_id:, period_start:, billable_metric_id:, **context}
        result
      end
    end
  end
end
