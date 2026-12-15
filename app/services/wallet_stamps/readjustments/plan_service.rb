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

      # One event to put under another wallet. original_code is the code of the original event, the one its
      # reversal nets; to_code is the wallet the usage goes to. What from_code and the writer's work are
      # depends on kind:
      #   :move            from_code = original_code: reverse the original, add the replacement under to_code.
      #   :rewrite         from_code is the code of the replacement that exists (the original is under
      #                    original_code): replace it with one under to_code.
      #   :repair          from_code = original_code; the pair was moved but its reversal no longer nets the
      #                    original (the client re-sent it with another value, or under another code), and
      #                    to_code is the code of the replacement that exists: produce the reversal again.
      #   :rewrite_repair  both: the reversal is stale under original_code, and the replacement under
      #                    from_code has to move on to to_code.
      # overflow_key is the key of the overflow (subscription, period, metric, code) the plan walked the move
      # for: a writer hands the keys it left undone back at that grain. For a standalone repair, whose
      # original code need not be an overflow key, it is the key of the metric's item of that code, or the
      # first item of the metric.
      # draft_invoice_id is the draft invoice the period is bound to, nil for the open period. charge_filter_id
      # is the charge filter the event is priced with, nil for the charge's own price.
      # enriched_at is when the original was enriched, which with the timestamp tells a writer whether an invoice
      # billed it (Guard.billed?).
      Move = Data.define(
        :transaction_id, :timestamp, :enriched_at, :from_code, :original_code, :to_code, :kind, :overflow_key, :draft_invoice_id, :charge_filter_id,
        :subscription_id, :period_start, :billable_metric_id, :charge_id, :value, :cost_cents,
        :charges_from_datetime, :charges_to_datetime
      )

      # What one metric of one period is planned with: the subscription the split names, the prices, and the
      # exact bounds of the period. period_start is the split's key, truncated to the second by the allocator;
      # the bounds are what the fees and the invoice subscriptions of the period carry.
      Scope = Data.define(:subscription, :period_start, :billable_metric_id, :charge, :amounts, :charges_from_datetime, :charges_to_datetime, :draft_invoice_id, :charge_filter_ids, :overflow_keys, :unpaid_billed_cents) do
        def cost_cents(value, price_bucket)
          value * BigDecimal(amounts.fetch(price_bucket)) * subscription.plan.amount.currency.subunit_to_unit
        end

        def charge_filter_id(price_bucket)
          charge_filter_ids[price_bucket]
        end

        def overflow_key_for(code)
          overflow_keys.fetch(code) { overflow_keys.values.first }
        end

        def move(transaction_id:, timestamp:, enriched_at:, from_code:, original_code:, to_code:, kind:, value:, price_bucket:, overflow_key: overflow_key_for(from_code))
          Move.new(
            transaction_id:, timestamp:, enriched_at:, from_code:, original_code:, to_code:, kind:, value:, overflow_key:, draft_invoice_id:, charge_filter_id: charge_filter_id(price_bucket),
            subscription_id: subscription.id,
            period_start:,
            billable_metric_id:,
            charge_id: charge.id,
            cost_cents: cost_cents(value, price_bucket),
            charges_from_datetime:,
            charges_to_datetime:
          )
        end
      end

      Entry = Data.define(:base_id, :timestamp, :enriched_at, :value, :price_bucket, :code, :original_code, :moved)

      # watermark: only events enriched up to it count (nil reads without a cut). amounts: the split of the
      # refresh the plan follows, per wallet. Both are required: a plan is of one refresh.
      def initialize(customer:, watermark:, amounts:)
        @customer = customer
        @watermark = watermark
        @amounts = amounts

        super
      end

      def call
        result.moves = []
        result.skipped = []
        @repairs = {}
        @period_cache = {}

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
        @items ||= begin
          wallets = customer.wallets.active.includes(:recurring_transaction_rules, :wallet_targets).in_application_order.reject(&:reserved_for_expiration_invoice?)

          DetectService.call!(wallets:, amounts:).items
        end
      end

      def plan_metric(subscription_id, period_start, billable_metric_id, group, several_active:)
        guard = Guard.call!(customer:, subscription_id:, period_start:, billable_metric_id:, several_active:, period_cache: @period_cache)
        return skip(guard.skip[:reason], **guard.skip.except(:reason)) if guard.skip

        subscription, billable_metric, charge, bounds = guard.subscription, guard.billable_metric, guard.charge, guard.bounds
        prices = prices_of(subscription, billable_metric, charge)
        billed = billed_set(guard.cut, charge, prices)

        unless billed_units_proved?(billed, subscription, billable_metric, bounds, prices)
          return skip(:billed_units_mismatch, invoice_id: guard.cut.invoice_id, charge_id: charge.id, billable_metric_id:, subscription_id:, period_start:)
        end

        scope = Scope.new(subscription:, period_start:, billable_metric_id:, charge:, amounts: prices[:amounts], charges_from_datetime: bounds.first, charges_to_datetime: bounds.last, draft_invoice_id: guard.draft_invoice_id, charge_filter_ids: prices[:filter_ids], overflow_keys: group.to_h { [it.code, it.key] }, unpaid_billed_cents: unpaid_billed_cents(billed, prices, subscription, guard.cut))
        entries = entries_of(read(subscription, billable_metric, bounds, prices, group.map(&:code).uniq, billed.map { it.except(:units) }), scope)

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

        {
          conditions:,
          amounts: [charge.properties["amount"], *filters.map { it.properties["amount"].presence || charge.properties["amount"] }],
          filter_ids: [nil, *filters.map(&:id)]
        }
      end

      # The billed set of the wallet-expiration invoice for this charge: per charge filter and wallet code, the
      # cuts and the units billed. The Guard has already skipped a fee that names a charge filter the charge lost.
      def billed_set(cut, charge, prices)
        return [] unless cut

        cut.groups.select { it.charge_id == charge.id }.map do |group|
          bucket = prices[:filter_ids].index(group.charge_filter_id) || raise(ArgumentError, "charge filter #{group.charge_filter_id} is not on charge #{charge.id}")

          {price_bucket: bucket, wallet_code: group.code, time_cut: group.time_cut, ingestion_cut: group.ingestion_cut, units: group.units}
        end
      end

      def billed_units_proved?(billed, subscription, billable_metric, (from, to), prices)
        return true if billed.empty?

        sums = BilledUnitsReader.call!(
          organization_id: customer.organization_id,
          code: billable_metric.code,
          external_subscription_id: subscription.external_id,
          from:,
          to:,
          billed: billed.map { it.except(:units) },
          price_bucket_conditions: prices[:conditions]
        ).sums

        billed.zip(sums).all? { |group, sum| sum == group[:units] }
      end

      # What of the billed events still counts against each wallet's share: what they cost, less what the wallet
      # paid on the expiration invoice. The share is the allocator's, capped by balances the invoice has already
      # taken that payment from, so counting the paid part again would take it twice; a failed invoice applied no
      # credit yet and counts in full. A wallet that paid for other fees too does not start below zero.
      def unpaid_billed_cents(billed, prices, subscription, cut)
        return {} if billed.empty?

        subunits = subscription.plan.amount.currency.subunit_to_unit
        paid = paid_on(cut.invoice_id, billed.map { it[:wallet_code].to_s })

        billed.group_by { it[:wallet_code].to_s }.to_h do |code, groups|
          cost = groups.sum { |group| group[:units] * BigDecimal(prices[:amounts].fetch(group[:price_bucket])) * subunits }

          [code, [cost - paid.fetch(code, 0), 0].max]
        end
      end

      def paid_on(invoice_id, wallet_codes)
        wallet_ids = customer.wallets.where(code: wallet_codes).select(:id)

        WalletTransaction.outbound.where(invoice_id:, wallet_id: wallet_ids).includes(:wallet).group_by { it.wallet.code.to_s }.transform_values { |transactions| transactions.sum(&:amount_cents) }
      end

      def read(subscription, billable_metric, (from, to), prices, wallet_codes, billed)
        EventsReader.call!(
          organization_id: customer.organization_id,
          code: billable_metric.code,
          external_subscription_id: subscription.external_id,
          wallet_codes: wallet_codes,
          from:,
          to:,
          watermark:,
          price_bucket_conditions: prices[:conditions],
          billed:
        ).rows
      end

      # One entry per original event, coded with the wallet that holds its usage now. A moved event has
      # a reversal that nets its original to zero and a replacement under the new code. A reversal that
      # is no longer the exact negation of its original (another value, or another code, which nets the total
      # but not the wallet's split) means the client re-sent the original: the pair is planned again as a repair.
      def entries_of(rows, scope)
        rows.group_by { base_id(it.transaction_id) }.flat_map do |base_id, group|
          originals = group.select { it.transaction_id == base_id }
          original = originals.first
          if originals.size > 1
            Rails.logger.warn("[wallet_stamps] readjustment duplicate transaction id, the first row is walked customer_id=#{customer.id} transaction_id=#{base_id} rows=#{originals.size}")
          end
          reversal = group.find { it.transaction_id.end_with?(ReadjustmentIds::REVERSAL_SUFFIX) }
          replacement = group.find { it.transaction_id.end_with?(ReadjustmentIds::REPLACEMENT_SUFFIX) }
          next [] unless original

          unless reversal
            if replacement
              Rails.logger.warn("[wallet_stamps] readjustment reversal missing, replacement left to the writer's ledger customer_id=#{customer.id} transaction_id=#{base_id}")
            end

            next [Entry.new(base_id:, timestamp: original.timestamp, enriched_at: original.enriched_at, value: original.value, price_bucket: original.price_bucket, code: original.wallet_code, original_code: original.wallet_code, moved: false)]
          end

          unless replacement
            Rails.logger.warn("[wallet_stamps] readjustment replacement missing, reversal left to the writer's ledger customer_id=#{customer.id} transaction_id=#{base_id}")
            next []
          end

          if reversal.value != -original.value || reversal.wallet_code != original.wallet_code
            @repairs[base_id] = scope.move(
              transaction_id: base_id, timestamp: original.timestamp, enriched_at: original.enriched_at, from_code: original.wallet_code, original_code: original.wallet_code, to_code: replacement.wallet_code,
              kind: :repair, value: original.value, price_bucket: original.price_bucket
            )
            result.moves << @repairs[base_id]
          end

          [Entry.new(base_id:, timestamp: original.timestamp, enriched_at: original.enriched_at, value: original.value, price_bucket: original.price_bucket, code: replacement.wallet_code, original_code: original.wallet_code, moved: true)]
        end
      end

      def base_id(transaction_id)
        ReadjustmentIds.original(transaction_id)
      end

      def walk(item, entries, scope)
        cost = ->(entry) { scope.cost_cents(entry.value, entry.price_bucket) }

        kept_total = scope.unpaid_billed_cents.fetch(item.code, 0)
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
        planned.each { |entry, to_code| replace_repair(entry, item, to_code, scope) }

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

      def replace_repair(entry, item, to_code, scope)
        repair = @repairs.delete(entry.base_id)
        result.moves.delete(repair) if repair
        result.moves << scope.move(
          transaction_id: entry.base_id,
          timestamp: entry.timestamp,
          enriched_at: entry.enriched_at,
          from_code: item.code,
          original_code: entry.original_code,
          to_code:,
          kind: move_kind(entry, repair),
          value: entry.value,
          price_bucket: entry.price_bucket,
          overflow_key: item.key
        )
      end

      # A rewrite of a pair whose reversal is stale (the client re-sent the original with another value) is
      # its own kind: the writer has to produce the reversal again as well as the replacement.
      def move_kind(entry, repair)
        return :move unless entry.moved

        repair ? :rewrite_repair : :rewrite
      end

      def skip(reason, **context)
        result.skipped << Skip.log(customer, reason, **context)
        result
      end
    end
  end
end
