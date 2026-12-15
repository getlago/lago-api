# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The one question both the arming refresh and the plan ask of a (subscription, period, metric): can a
    # run plan it? Answers with what the plan needs (the subscription, the metric, the charge and the bounds
    # of the period), or the first reason it cannot, so a refresh never arms a run that the plan skips. The one
    # skip only the plan can find, billed units that do not add up to the invoice's, is remembered per invoice
    # (Marker.unproven) and given back here as a skip for as long as the invoice is the same.
    class Guard < BaseService
      Result = BaseResult[:subscription, :billable_metric, :charge, :bounds, :draft_invoice_id, :cut, :skip]

      # What a wallet-expiration invoice of a period billed: per fee (charge, charge filter, wallet code),
      # the time cut, the ingestion cut and the units it billed.
      Cut = Data.define(:invoice_id, :groups)
      CutGroup = Data.define(:charge_id, :charge_filter_id, :code, :time_cut, :ingestion_cut, :units)
      ProgressiveCheck = Data.define(:skip, :cut)
      PeriodCheck = Data.define(:bounds, :draft_invoice_id, :cut, :skip)

      # Everything about a period that decides whether it can be planned, whoever asks: the bounds, the draft
      # invoice it is bound to (nil for the open period), the cut of its wallet-expiration invoice and the
      # skip. Public, so a writer can run it again inside its own lock right before writing, and drop the
      # moves of a period that has since been billed, got a coupon or closed. period_start is the key of the
      # split, as the plan reports it.
      def self.period_check(subscription:, period_start:)
        started = Time.zone.parse(period_start)
        dates = Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true)
        draft = nil

        if dates.charges_from_datetime && dates.charges_from_datetime.to_i == started.to_i
          bounds = [dates.charges_from_datetime, dates.charges_to_datetime]
          return refused_period(reason: :active_coupon_in_open_period) if subscription.customer.applied_coupons.active.exists?
        else
          draft = InvoiceSubscription
            .joins(:invoice)
            .merge(Invoice.draft)
            .where(subscription:, charges_from_datetime: started...(started + 1.second))
            .first

          return refused_period(reason: :period_not_open) unless draft
          return refused_period(reason: :draft_with_coupons, invoice_id: draft.invoice_id) if draft.invoice.coupons_amount_cents.positive?

          bounds = [draft.charges_from_datetime, draft.charges_to_datetime]
        end

        progressive = progressive_check(subscription:, charges_from_datetime: bounds.first)

        PeriodCheck.new(bounds:, draft_invoice_id: draft&.invoice_id, cut: progressive.cut, skip: progressive.skip)
      end

      def self.refused_period(**skip)
        PeriodCheck.new(bounds: nil, draft_invoice_id: nil, cut: nil, skip:)
      end

      # Whether the progressive billing invoices of a period let it be planned: the skip, or the cut of the
      # wallet-expiration invoice cut last (nil when there is none). Expiring wallets are terminated by parallel
      # jobs, so the invoice created last need not be the one cut last; its fees are cumulative from the
      # period start, which is why the later cut is the one that says what was billed.
      def self.progressive_check(subscription:, charges_from_datetime:)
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
        return ProgressiveCheck.new(skip: {reason: :progressive_invoice_in_period, invoice_id: threshold.id}, cut: nil) if threshold
        return ProgressiveCheck.new(skip: nil, cut: nil) if invoices.empty?

        cuts = invoices.index_with { cut_of(it, subscription) }
        unprovable = cuts.key(nil)
        return ProgressiveCheck.new(skip: {reason: :billed_set_not_provable, invoice_id: unprovable.id}, cut: nil) if unprovable

        latest = cuts.max_by { |invoice, cut| [cut.groups.map(&:time_cut).max, invoice.created_at] }.last
        ProgressiveCheck.new(skip: nil, cut: latest)
      end

      # Whether the invoice that has this cut billed the event a move stands for: dated up to the time cut and
      # enriched up to the ingestion cut, of the group of its charge, charge filter and wallet code. The
      # plan's read applies the same rule in SQL (BilledSql); a writer holding a move applies it here.
      def self.billed?(move, cut)
        return false unless cut

        group = cut.groups.find do
          it.charge_id == move.charge_id && it.charge_filter_id == move.charge_filter_id && it.code.to_s == move.original_code.to_s
        end

        !group.nil? && move.timestamp <= group.time_cut && move.enriched_at <= group.ingestion_cut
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
      # unproven: the invoices whose billed set a run could not prove, per (subscription, period, metric): a
      # refresh does not arm for a period the plan would skip for the same invoice again.
      def initialize(customer:, subscription_id:, period_start:, billable_metric_id:, several_active:, subscription: nil, period_cache: {}, unproven: {})
        @customer = customer
        @subscription = subscription
        @period_cache = period_cache
        @unproven = unproven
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

      attr_reader :customer, :subscription, :period_cache, :unproven, :subscription_id, :period_start, :billable_metric_id, :several_active

      def check_period(charge_id)
        period = (period_cache[[subscription_id, period_start]] ||= self.class.period_check(subscription: result.subscription, period_start:))
        result.bounds = period.bounds
        result.draft_invoice_id = period.draft_invoice_id
        result.cut = period.cut
        skip = period.skip || lost_filter_skip || unproven_skip

        refuse(skip[:reason], {charge_id:, **skip.except(:reason)}) if skip
      end

      def lost_filter_skip
        cut = result.cut
        return unless cut

        groups = cut.groups.select { it.charge_id == result.charge.id && it.charge_filter_id }
        return if groups.empty? || (groups.map(&:charge_filter_id) - result.charge.filters.ids).empty?

        {reason: :billed_set_not_provable, invoice_id: cut.invoice_id}
      end

      def unproven_skip
        cut = result.cut
        return unless cut && unproven[[subscription_id, period_start, billable_metric_id]] == cut.invoice_id

        {reason: :billed_units_mismatch, invoice_id: cut.invoice_id}
      end

      def refuse(reason, context)
        result.skip = {reason:, subscription_id:, period_start:, billable_metric_id:, **context}
        result
      end
    end
  end
end
