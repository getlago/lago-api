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
    # goes back to an earlier wallet, and usage no later wallet covers stays where it is. An event that
    # costs nothing or less stays too: handing a credit to a payer would grow what that payer owes.
    class PlanService < BaseService
      Result = BaseResult[:moves, :skipped]

      Move = Data.define(
        :transaction_id, :timestamp, :from_code, :to_code, :kind,
        :subscription_id, :period_start, :billable_metric_id, :charge_id, :value, :cost_cents
      )

      # What one metric of one period is planned with: the subscription the split names, and the prices.
      Scope = Data.define(:subscription, :period_start, :billable_metric_id, :charge, :amounts) do
        def cost_cents(value, price_bucket)
          value * BigDecimal(amounts.fetch(price_bucket)) * subscription.plan.amount.currency.subunit_to_unit
        end

        def move(transaction_id:, timestamp:, from_code:, to_code:, kind:, value:, price_bucket:)
          Move.new(
            transaction_id:, timestamp:, from_code:, to_code:, kind:, value:,
            subscription_id: subscription.id,
            period_start:,
            billable_metric_id:,
            charge_id: charge.id,
            cost_cents: cost_cents(value, price_bucket)
          )
        end
      end

      Entry = Data.define(:base_id, :timestamp, :value, :price_bucket, :code, :moved)

      REVERSAL_SUFFIX = "-wallet-readjustment-reversal"
      REPLACEMENT_SUFFIX = "-wallet-readjustment-replacement"

      # watermark: only events enriched up to it count. amounts: the split of the refresh the plan
      # follows, per wallet; the split the wallets store when not given.
      def initialize(customer:, watermark: nil, amounts: nil)
        @customer = customer
        @watermark = watermark
        @amounts = amounts

        super
      end

      def call
        result.moves = []
        result.skipped = []
        @repairs = {}

        return result unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

        several_active = customer.active_subscriptions.count > 1

        items.group_by { [it.subscription_id, it.period_start, it.billable_metric_id] }.each do |(subscription_id, period_start, billable_metric_id), group|
          plan_metric(subscription_id, period_start, billable_metric_id, group, several_active:)
        end

        result.moves.sort_by! { [it.timestamp, it.transaction_id] }
        result
      end

      private

      attr_reader :customer, :watermark, :amounts

      def items
        @items ||= if amounts
          wallets = customer.wallets.active.includes(:recurring_transaction_rules, :wallet_targets).in_application_order.reject(&:reserved_for_expiration_invoice?)

          DetectService.call!(wallets:, amounts:).items
        else
          DetectService.for_customer(customer).items
        end
      end

      def plan_metric(subscription_id, period_start, billable_metric_id, group, several_active:)
        subscription = customer.subscriptions.find_by(id: subscription_id)
        return skip(:subscription_not_found, subscription_id:) unless subscription

        billable_metric = customer.organization.billable_metrics.find_by(id: billable_metric_id)
        return unless billable_metric

        check = ChargeCheck.call!(subscription:, billable_metric:)
        charge_id = check.charge&.id || check.skip[:charge_id]
        return skip(:several_subscriptions, subscription_id:, billable_metric_id:, charge_id:) if several_active
        return skip(check.skip[:reason], subscription_id:, **check.skip.except(:reason)) if check.skip

        charge = check.charge
        bounds = period_bounds(subscription, period_start, charge)
        return unless bounds

        progressive = progressive_invoice(subscription, bounds.first)
        return skip(:progressive_invoice_in_period, subscription_id:, billable_metric_id:, charge_id:, invoice_id: progressive.id) if progressive

        prices = prices_of(subscription, billable_metric, charge)
        scope = Scope.new(subscription:, period_start:, billable_metric_id:, charge:, amounts: prices[:amounts])
        entries = entries_of(read(subscription, billable_metric, bounds, prices, group.map(&:code).uniq), scope)

        group.each { walk(it, entries, scope) }
      end

      # The charge's own price first, then one per charge filter, in the order the reader numbers them.
      def prices_of(subscription, billable_metric, charge)
        store = Events::Stores::ClickhouseStore.new(billing_context: Billing::Context.from(subscription:), boundaries: nil, code: billable_metric.code)

        ActiveRecord::Associations::Preloader.new(records: [charge], associations: {filters: {values: :billable_metric_filter}}).call
        filters = charge.filters.to_a

        conditions = filters.map do |filter|
          matching_and_ignored = Events::BillingPeriodFilters::MatchingAndIgnoredService.call!(
            target_filter: Events::BillingPeriodFilters::FilterTarget.from_charge(charge:, filter:)
          )

          store.filters_condition_sql(matching_filters: matching_and_ignored.matching_filters, ignored_filters: matching_and_ignored.ignored_filters)
        end

        {conditions:, amounts: [charge.properties["amount"], *filters.map { it.properties["amount"].presence || charge.properties["amount"] }]}
      end

      def period_bounds(subscription, period_start, charge)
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
          skip(:draft_with_coupons, subscription_id: subscription.id, billable_metric_id: charge.billable_metric_id, charge_id: charge.id, invoice_id: draft.invoice_id)
          return
        end

        [draft.charges_from_datetime, draft.charges_to_datetime]
      end

      # A progressive billing invoice (usage threshold or wallet expiration) is built with the boundaries
      # of the whole open period, so the events it billed cannot be told apart by time, and the split after
      # it is not proved to hold the share of the code. Failed ones count: the allocator nets them too.
      def progressive_invoice(subscription, from)
        InvoiceSubscription
          .joins(:invoice)
          .merge(Invoice.where(status: %i[finalized failed]).progressive_billing)
          .where(subscription:, charges_from_datetime: from...(from + 1.second))
          .first&.invoice
      end

      def read(subscription, billable_metric, (from, to), prices, wallet_codes)
        EventsReader.call!(
          organization_id: customer.organization_id,
          code: billable_metric.code,
          external_subscription_id: subscription.external_id,
          wallet_codes: wallet_codes,
          from:,
          to:,
          watermark:,
          price_bucket_conditions: prices[:conditions]
        ).rows
      end

      # One entry per original event, coded with the wallet that holds its usage now. A moved event has
      # a reversal that nets its original to zero and a replacement under the new code. A reversal that
      # is no longer the exact negation of its original means the client re-sent the original with
      # another value: the pair is planned again as a repair.
      def entries_of(rows, scope)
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
            @repairs[base_id] = scope.move(
              transaction_id: base_id, timestamp: original.timestamp, from_code: original.wallet_code, to_code: replacement.wallet_code,
              kind: :repair, value: original.value, price_bucket: original.price_bucket
            )
            result.moves << @repairs[base_id]
          end

          [Entry.new(base_id:, timestamp: original.timestamp, value: original.value, price_bucket: original.price_bucket, code: replacement.wallet_code, moved: true)]
        end
      end

      def base_id(transaction_id)
        transaction_id.delete_suffix(REVERSAL_SUFFIX).delete_suffix(REPLACEMENT_SUFFIX)
      end

      def walk(item, entries, scope)
        cost = ->(entry) { scope.cost_cents(entry.value, entry.price_bucket) }

        kept_total = 0
        kept = 0
        past = []
        entries.select { it.code == item.code }.sort_by { [it.timestamp, it.base_id] }.each do |entry|
          if kept_total < item.share
            kept_total += cost.call(entry)
            kept += 1
          elsif cost.call(entry).positive?
            past << entry
          end
        end

        planned = assign(past, item.payers, cost)
        planned.each { |entry, to_code| replace_repair(entry, item.code, to_code, scope) }

        Rails.logger.info(
          "[wallet_stamps] readjustment plan customer_id=#{customer.id} subscription_id=#{scope.subscription.id} period_start=#{scope.period_start} " \
          "billable_metric_id=#{item.billable_metric_id} charge_id=#{scope.charge.id} code=#{item.code} share=#{item.share} kept=#{kept} moving=#{planned.size} " \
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

      def replace_repair(entry, from_code, to_code, scope)
        repair = @repairs.delete(entry.base_id)
        result.moves.delete(repair) if repair
        result.moves << scope.move(
          transaction_id: entry.base_id,
          timestamp: entry.timestamp,
          from_code:,
          to_code:,
          kind: entry.moved ? :rewrite : :move,
          value: entry.value,
          price_bucket: entry.price_bucket
        )
      end

      def skip(reason, **context)
        result.skipped << Skip.log(customer, reason, **context)
        result
      end
    end
  end
end
