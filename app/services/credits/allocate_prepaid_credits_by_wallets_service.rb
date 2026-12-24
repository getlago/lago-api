# frozen_string_literal: true

module Credits
  class AllocatePrepaidCreditsByWalletsService < BaseService
    Result = BaseResult[:wallet_transactions, :billable_metric_amounts]

    # Coupon and credit note amounts are stored with 5 decimals, so fees that add up to a whole cent
    # can miss it by a few hundred-thousandths. A wallet that rounds less than this above its share
    # does not pay above its fees.
    SHARE_ROUNDING_TOLERANCE = BigDecimal("0.001")

    def initialize(invoice:)
      @invoice = invoice

      super(nil)
    end

    def call
      result.wallet_transactions ||= {}
      result.billable_metric_amounts ||= {}
      return result if wallets.empty?

      calculate_wallet_transactions
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_accessor :invoice

    delegate :customer, to: :invoice

    def calculate_wallet_transactions
      round_wallet_shares(unrounded_allocations).each do |allocation|
        amount_cents = allocation[:amount_cents]
        next if amount_cents <= 0

        result.wallet_transactions[allocation[:wallet]] = amount_cents
        result.billable_metric_amounts[allocation[:wallet]] =
          charge_amounts_by_subscription(entries_summing_to(allocation[:entries], amount_cents))
      end
    end

    # What each wallet would pay for each fee key, in application order, before any rounding.
    def unrounded_allocations
      ordered_remaining_amounts = calculate_amounts_for_fees_by_type_and_bm
      remaining_invoice_amount = invoice.total_amount_cents
      allocations = []

      wallets.each do |wallet|
        wallet.reload
        remaining_wallet_balance = wallet.balance_cents
        wallet_fee_transactions = []
        wallet_targets_array = wallet.wallet_targets.map do |wt|
          if wt&.billable_metric_id
            ["charge", wt.billable_metric_id]
          end
        end
        wallet_types_array = wallet.allowed_fee_types

        ordered_remaining_amounts.each do |fee_key, remaining_amount|
          next if remaining_amount <= 0

          next unless applicable_fee?(fee_key:, targets: wallet_targets_array, types: wallet_types_array, wallet:)

          next if remaining_wallet_balance <= 0

          transaction_amount = [remaining_amount, remaining_wallet_balance, remaining_invoice_amount].min
          next if transaction_amount <= 0

          ordered_remaining_amounts[fee_key] -= transaction_amount
          remaining_invoice_amount -= transaction_amount
          remaining_wallet_balance -= transaction_amount
          wallet_fee_transactions << {
            fee_key: fee_key,
            amount_cents: transaction_amount
          }
        end
        share = wallet.balance_cents - remaining_wallet_balance
        next if share <= 0

        allocations << {wallet:, entries: wallet_fee_transactions, share:, targets: wallet_targets_array, types: wallet_types_array}
      end

      allocations
    end

    # Wallets are rounded together on the running total of their shares, so they pay the invoice in
    # whole cents without a cent left over or paid twice. A wallet whose rounding would go above its
    # share floors instead when the later wallets, rounded by the same rule, still pay the cent it
    # leaves, so it stays within its fees. It does not floor when a later wallet that cannot pay what
    # this wallet leaves of its fees would then pay more and go as far or further above its share than
    # this wallet would: the cent would only move above another wallet's fees.
    def round_wallet_shares(allocations)
      @rounded_amounts = {}
      total = 0
      @running_totals = allocations.map { total += it[:share] }
      allocations.zip(rounded_amounts(allocations, 0, 0)).map do |allocation, amount_cents|
        allocation.merge(amount_cents:)
      end
    end

    # What the wallets from index on pay in whole cents, each within its balance. Memoized on what is
    # already paid, as each wallet looks ahead at both of its roundings.
    def rounded_amounts(allocations, index, already_paid)
      return [] if index == allocations.size

      @rounded_amounts[[index, already_paid]] ||= begin
        allocation = allocations[index]
        running_total = @running_totals[index]
        rounded_cents = capped_amount(allocation, running_total.round - already_paid, already_paid)
        amounts = [rounded_cents, *rounded_amounts(allocations, index + 1, already_paid + rounded_cents)]

        if rounded_cents - allocation[:share] > SHARE_ROUNDING_TOLERANCE
          floored_cents = capped_amount(allocation, running_total.floor - already_paid, already_paid)
          if floored_cents != rounded_cents
            floored_amounts = [floored_cents, *rounded_amounts(allocations, index + 1, already_paid + floored_cents)]
            amounts = floored_amounts if floor_allowed?(allocations.drop(index), floored_amounts, amounts)
          end
        end

        amounts
      end
    end

    def floor_allowed?(allocations, floored_amounts, rounded_amounts)
      allocation, *later_allocations = allocations
      above_share = rounded_amounts.first - allocation[:share]
      left_cents = allocation[:share] - floored_amounts.first

      floored_amounts.sum >= rounded_amounts.sum &&
        later_allocations.zip(floored_amounts.drop(1), rounded_amounts.drop(1)).all? do |later, floored_paid, rounded_paid|
          floored_paid <= rounded_paid ||
            can_pay_from_fees_of?(later, allocation, left_cents) ||
            floored_paid - later[:share] < above_share
        end
    end

    # The later wallet does not need to apply to every fee the earlier one paid, only to enough of
    # them to cover what flooring leaves.
    def can_pay_from_fees_of?(later, allocation, left_cents)
      shared_entries = allocation[:entries].select do |entry|
        applicable_fee?(fee_key: entry[:fee_key], targets: later[:targets], types: later[:types], wallet: later[:wallet])
      end

      shared_entries.any? && shared_entries.sum { it[:amount_cents] } >= left_cents
    end

    def capped_amount(allocation, amount_cents, already_paid)
      [amount_cents, allocation[:wallet].balance_cents, invoice.total_amount_cents - already_paid].min.to_i
    end

    # The wallet's entries moved by the cents its rounding added or removed, so what it is recorded
    # to have paid per billable metric never adds up to more than its transaction.
    def entries_summing_to(entries, amount_cents)
      difference = amount_cents - entries.sum { it[:amount_cents] }

      entries.reverse.map do |entry|
        adjustment = [difference, -entry[:amount_cents]].max
        difference -= adjustment
        entry.merge(amount_cents: entry[:amount_cents] + adjustment)
      end.reverse
    end

    # What the wallet paid for charge usage, excluding taxes, per subscription and billable metric,
    # targeted usage apart, so usage can later be attributed to the wallets that paid for it. A fee
    # key can span several subscriptions of the invoice, so what the wallet paid for it is split
    # between them by their fees.
    def charge_amounts_by_subscription(wallet_fee_transactions)
      amounts = Hash.new { |hash, subscription_id| hash[subscription_id] = Hash.new(0) }

      wallet_fee_transactions.each do |transaction|
        fee_key = transaction[:fee_key]
        next unless fee_key.first == "charge"

        paid = transaction[:amount_cents].to_d
        shares = fee_shares[fee_key]
        total_cap = shares.values.sum { it[:cap] }

        key = WalletTransaction.billable_metric_amount_key(fee_key.second, fee_key.third)

        shares.each do |subscription_id, share|
          amounts[subscription_id][key] += tax_exclusive(share, paid * share[:cap] / total_cap)
        end
      end

      round_on_running_total(amounts)
    end

    # Rounded on the running total, so the parts never add up to more than the wallet transaction.
    def round_on_running_total(amounts)
      running_total = 0

      amounts.transform_values do |by_metric|
        by_metric.transform_values do |amount|
          rounded = (running_total + amount).round - running_total.round
          running_total += amount
          rounded
        end
      end
    end

    # A fee's cap covers its taxes too, so what a wallet paid for a subscription's fees is split the
    # same way. Subscriptions sharing a fee key can be taxed differently, hence one share each.
    def tax_exclusive(share, amount)
      if share[:taxes].zero?
        amount
      else
        amount * share[:sub_total] / (share[:sub_total] + share[:taxes])
      end
    end

    # Per fee key and subscription: what its fees cap at, their amount before tax, and their tax.
    def fee_shares
      @fee_shares ||= Hash.new do |hash, fee_key|
        hash[fee_key] = Hash.new { |shares, subscription_id| shares[subscription_id] = {cap: 0, sub_total: 0, taxes: 0} }
      end
    end

    def calculate_amounts_for_fees_by_type_and_bm
      remaining = Hash.new(0)
      fees = invoice.persisted? ? invoice.fees.includes(:charge) : invoice.fees
      booked_tax = invoice.booked_tax_by_fee

      fees.each do |fee|
        next if fee.sub_total_excluding_taxes_amount_cents == 0

        cap = fee.sub_total_excluding_taxes_amount_cents +
          booked_tax.fetch(fee) -
          fee.precise_credit_notes_amount_cents

        next if cap <= 0
        key = [fee.fee_type, fee.charge&.billable_metric_id]
        if fee.organization.events_targeting_wallets_enabled? && fee.charge&.accepts_target_wallet
          key << fee.grouped_by&.dig("target_wallet_code")
        end
        remaining[key] += cap
        share = fee_shares[key][fee.subscription_id]
        share[:cap] += cap
        share[:sub_total] += fee.sub_total_excluding_taxes_amount_cents
        share[:taxes] += booked_tax.fetch(fee)
      end

      ordered = remaining.sort_by { |_, v| -v }.to_h
      reconcile_remaining_amounts(ordered)
    end

    def reconcile_remaining_amounts(ordered_remaining_amounts)
      return ordered_remaining_amounts if ordered_remaining_amounts.empty?

      precise_total = ordered_remaining_amounts.values.sum
      difference = invoice.total_amount_cents - precise_total

      # Only reconcile small rounding differences (at most 1 cent per fee bucket).
      return ordered_remaining_amounts if difference <= 0
      return ordered_remaining_amounts if difference > ordered_remaining_amounts.size

      largest_key = ordered_remaining_amounts.keys.first
      ordered_remaining_amounts[largest_key] += difference
      ordered_remaining_amounts
    end

    # The events processor repeats this rule in SQL (topWalletCodeQuery): change both together. Compared in wallet_spec.rb.
    def applicable_fee?(fee_key:, targets:, types:, wallet:)
      target_wallet_code = fee_key[2]

      # If fee has target_wallet_code, only matching wallet can apply credits
      if target_wallet_code.present?
        return wallet.code == target_wallet_code
      end

      fee_key_without_wallet = fee_key.first(2)
      target_match = targets.include?(fee_key_without_wallet)
      type_match = types.include?(fee_key.first)
      unrestricted_wallet = targets.empty? && types.empty?

      target_match || type_match || unrestricted_wallet
    end

    def wallets
      @wallets ||= begin
        scope = customer.wallets.active.includes(:wallet_targets).with_positive_balance
        scope = scope.where(balance_currency: invoice.currency) if invoice.currency.present?
        expiring_wallet_first(scope.in_application_order.reject { reserved_for_another_invoice?(it) })
      end
    end

    def reserved_for_another_invoice?(wallet)
      wallet.id != expiring_wallet_id && wallet.reserved_for_expiration_invoice?
    end

    # The invoice issued when a wallet expires spends that wallet before the customer's other wallets.
    def expiring_wallet_first(wallets)
      wallets.partition { it.id == expiring_wallet_id }.flatten
    end

    def expiring_wallet_id
      return @expiring_wallet_id if defined?(@expiring_wallet_id)

      @expiring_wallet_id = (invoice.applied_wallet_expiration&.wallet_id if invoice.triggered_by_wallet_expiration?)
    end
  end
end
