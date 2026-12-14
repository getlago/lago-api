# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # Walks the stamped events of a customer's open period in time order and says which of them the
    # wallet they are stamped with cannot pay for, and which wallet pays for them instead. Reads, and
    # writes nothing.
    #
    # An event is kept by its wallet while the running total before it is under the wallet's share,
    # so the event that crosses the share is the boundary and stays. Every later event moves to the
    # first wallet after it that still covers the code's key, one pass in priority order. A move never
    # goes back to an earlier wallet, and usage no later wallet covers stays where it is.
    class PlanService < BaseService
      Result = BaseResult[:moves, :skipped]

      Move = Data.define(:transaction_id, :timestamp, :from_code, :to_code, :kind)

      Entry = Data.define(:base_id, :timestamp, :value, :price_bucket, :code, :moved)

      REVERSAL_SUFFIX = "-wallet-readjustment-reversal"
      REPLACEMENT_SUFFIX = "-wallet-readjustment-replacement"

      def initialize(customer:, watermark: nil)
        @customer = customer
        @watermark = watermark || Marker.read(customer)[:watermark]

        super
      end

      def call
        result.moves = []
        result.skipped = []

        return result unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

        subscriptions = customer.active_subscriptions.to_a
        return skip(:several_subscriptions) if subscriptions.size > 1
        return result if subscriptions.empty?

        items.group_by { [it.subscription_id, it.period_start, it.billable_metric_id] }.each do |(_, period_start, billable_metric_id), group|
          plan_metric(subscriptions.first, period_start, billable_metric_id, group)
        end

        result.moves.sort_by! { [it.timestamp, it.transaction_id] }
        result
      end

      private

      attr_reader :customer, :watermark

      def items
        @items ||= begin
          wallets = customer.wallets.active.includes(:recurring_transaction_rules, :wallet_targets).in_application_order.reject(&:reserved_for_expiration_invoice?)

          DetectService.call!(wallets:, amounts: wallets.index_with(&:ongoing_billable_metric_amounts)).items
        end
      end

      def plan_metric(subscription, period_start, billable_metric_id, group)
        billable_metric = customer.organization.billable_metrics.find_by(id: billable_metric_id)
        return unless billable_metric

        charge = chargeable(subscription, billable_metric)
        return unless charge

        bounds = period_bounds(subscription, period_start)
        return unless bounds

        prices = prices_of(subscription, billable_metric, charge)
        entries = entries_of(read(subscription, billable_metric, bounds, prices))

        group.each { walk(it, entries, prices[:amounts], subscription:, period_start:) }
      end

      def chargeable(subscription, billable_metric)
        charges = subscription.plan.charges.where(billable_metric_id: billable_metric.id).to_a
        charge = charges.first

        if !billable_metric.sum_agg? || billable_metric.recurring? || billable_metric.rounding_function.present?
          skip(:metric_not_supported, billable_metric_id: billable_metric.id)
        elsif charges.size != 1
          skip(:several_charges_on_metric, billable_metric_id: billable_metric.id)
        elsif !charge.standard? || charge.pay_in_advance? || charge.applied_pricing_unit.present?
          skip(:charge_not_supported, charge_id: charge.id)
        elsif charge.properties["amount"].blank?
          skip(:charge_without_amount, charge_id: charge.id)
        else
          return charge
        end

        nil
      end

      # The charge's own price first, then one per charge filter, in the order the reader numbers them.
      def prices_of(subscription, billable_metric, charge)
        store = Events::Stores::ClickhouseStore.new(billing_context: Billing::Context.from(subscription:), boundaries: nil, code: billable_metric.code)

        conditions = charge.filters.map do |filter|
          matching_and_ignored = Events::BillingPeriodFilters::MatchingAndIgnoredService.call!(
            target_filter: Events::BillingPeriodFilters::FilterTarget.from_charge(charge:, filter:)
          )

          store.filters_condition_sql(matching_filters: matching_and_ignored.matching_filters, ignored_filters: matching_and_ignored.ignored_filters)
        end

        {conditions:, amounts: [charge.properties["amount"], *charge.filters.map { it.properties["amount"].presence || charge.properties["amount"] }]}
      end

      def period_bounds(subscription, period_start)
        started = Time.zone.parse(period_start)
        dates = Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true)
        from = dates.charges_from_datetime
        to = dates.charges_to_datetime

        return [from, to] if from && (from.to_i == started.to_i)

        draft = InvoiceSubscription
          .joins(:invoice)
          .merge(Invoice.draft)
          .where(subscription:, charges_from_datetime: started...(started + 1.second))
          .first
        return unless draft

        if draft.invoice.coupons_amount_cents.positive?
          skip(:draft_with_coupons, invoice_id: draft.invoice_id)
          return
        end

        [draft.charges_from_datetime, draft.charges_to_datetime]
      end

      # Events a finalized progressive billing or wallet expiration invoice of the period billed never move.
      def billed_until(subscription, from)
        InvoiceSubscription
          .joins(:invoice)
          .merge(Invoice.finalized.progressive_billing)
          .where(subscription:, charges_from_datetime: from...(from + 1.second))
          .maximum(:charges_to_datetime)
      end

      def read(subscription, billable_metric, (from, to), prices)
        EventsReader.call!(
          organization_id: customer.organization_id,
          code: billable_metric.code,
          external_subscription_id: subscription.external_id,
          from:,
          to:,
          after: billed_until(subscription, from),
          watermark:,
          price_bucket_conditions: prices[:conditions]
        ).rows
      end

      # One entry per original event, coded with the wallet that holds its usage now. A moved event has
      # a reversal that nets its original to zero and a replacement under the new code. A reversal that
      # is no longer the exact negation of its original means the client re-sent the original with
      # another value: the pair is planned again as a repair.
      def entries_of(rows)
        rows.group_by { base_id(it.transaction_id) }.flat_map do |base_id, group|
          original = group.find { it.transaction_id == base_id }
          reversal = group.find { it.transaction_id.end_with?(REVERSAL_SUFFIX) }
          replacement = group.find { it.transaction_id.end_with?(REPLACEMENT_SUFFIX) }
          next [] unless original

          unless reversal
            next [Entry.new(base_id:, timestamp: original.timestamp, value: original.value, price_bucket: original.price_bucket, code: original.wallet_code, moved: false)]
          end

          unless replacement
            Rails.logger.warn("[wallet_stamps] readjustment lost replacement customer_id=#{customer.id} transaction_id=#{base_id}")
            next []
          end

          if reversal.value != -original.value
            result.moves << Move.new(transaction_id: base_id, timestamp: original.timestamp, from_code: original.wallet_code, to_code: replacement.wallet_code, kind: :repair)
          end

          [Entry.new(base_id:, timestamp: original.timestamp, value: original.value, price_bucket: original.price_bucket, code: replacement.wallet_code, moved: true)]
        end
      end

      def base_id(transaction_id)
        transaction_id.delete_suffix(REVERSAL_SUFFIX).delete_suffix(REPLACEMENT_SUFFIX)
      end

      def walk(item, entries, amounts, subscription:, period_start:)
        subunit = subscription.plan.amount.currency.subunit_to_unit
        cost = ->(entry) { entry.value * BigDecimal(amounts.fetch(entry.price_bucket)) * subunit }

        kept_total = 0
        kept = 0
        past = []
        entries.select { it.code == item.code }.sort_by { [it.timestamp, it.base_id] }.each do |entry|
          if kept_total < item.share
            kept_total += cost.call(entry)
            kept += 1
          else
            past << entry
          end
        end

        planned = assign(past, item.payers, cost)
        planned.each { |entry, to_code| replace_repair(entry, item.code, to_code) }

        Rails.logger.info(
          "[wallet_stamps] readjustment plan customer_id=#{customer.id} subscription_id=#{subscription.id} period_start=#{period_start} " \
          "billable_metric_id=#{item.billable_metric_id} code=#{item.code} share=#{item.share} kept=#{kept} moving=#{planned.size} " \
          "targets=#{planned.map(&:last).uniq.join(",")}"
        )
      end

      # The payer that is current takes the event, and the event that uses its last cent still goes to it.
      def assign(past, payers, cost)
        remaining = payers.map { |code, cents| [code, BigDecimal(cents.to_s)] }

        past.filter_map do |entry|
          remaining.shift while remaining.any? && remaining.first.last <= 0
          next if remaining.empty?

          remaining.first[1] -= cost.call(entry)
          [entry, remaining.first.first]
        end
      end

      def replace_repair(entry, from_code, to_code)
        result.moves.reject! { it.transaction_id == entry.base_id && it.kind == :repair }
        result.moves << Move.new(
          transaction_id: entry.base_id,
          timestamp: entry.timestamp,
          from_code:,
          to_code:,
          kind: entry.moved ? :rewrite : :move
        )
      end

      def skip(reason, **context)
        Rails.logger.info("[wallet_stamps] readjustment skipped reason=#{reason} customer_id=#{customer.id} #{context.map { |key, value| "#{key}=#{value}" }.join(" ")}".strip)
        result.skipped << {reason:, **context}
        result
      end
    end
  end
end
