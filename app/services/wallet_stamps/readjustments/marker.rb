# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # What a customer's arming refreshes compare an overflow with, per (subscription, period, metric, code).
    #
    # The marker is the overflow the last run planned against: only the readjustment job writes it, after
    # its plan, so an overflow whose run never happened or died is still unplanned here. The skip is the
    # overflow a refresh found no run could plan (several subscriptions, an unsupported metric, a period
    # with a progressive invoice...). It lives apart and for an hour only, so that once the reason is gone
    # the guard is asked again even when the overflow has not moved. Losing either costs one empty run.
    class Marker
      TTL = 30.days
      SKIP_TTL = 1.hour
      # Part of both cache keys. A writer that corrects what the dry run only planned bumps it on deploy,
      # so a key remembered as planned is asked about again instead of waiting out the 30 days.
      VERSION = 1
      # What an event can cost is not known to a refresh, so a move of the overflow smaller than 100 subunits
      # (1 USD, or 100 units of a zero-decimal currency) is taken for the rounding of the allocator's
      # running total.
      MEANINGFUL_CHANGE_CENTS = 100

      def self.read(customer)
        Rails.cache.read(key(customer)) || {}
      end

      # What a run planned and what is skipped, in one round trip.
      def self.known(customer)
        entries = Rails.cache.read_multi(key(customer), skip_key(customer))
        skipped = fresh_skip(entries[skip_key(customer)])

        {planned: entries.dig(key(customer), :overflow) || {}, skipped: skipped[:overflow], skipped_at: skipped[:skipped_at]}
      end

      # A key skipped more than SKIP_TTL ago is no longer known, whatever rewrites of the entry carried it
      # forward since: the cache TTL is renewed by each write, the hour of a key is its own.
      def self.fresh_skip(entry)
        return {overflow: {}, skipped_at: {}} unless entry

        limit = SKIP_TTL.ago
        times = entry[:skipped_at].select { |_, at| at > limit }

        {overflow: entry[:overflow].slice(*times.keys), skipped_at: times}
      end

      def self.write(customer, overflow:)
        Rails.cache.write(key(customer), {overflow:}, expires_in: TTL)
      end

      def self.read_skip(customer)
        overflow = fresh_skip(Rails.cache.read(skip_key(customer)))[:overflow]

        overflow.empty? ? {} : {overflow:}
      end

      # skipped_at: when each key was skipped, for the keys that are carried over from an earlier entry.
      def self.write_skip(customer, overflow:, skipped_at: {})
        now = Time.current
        times = overflow.keys.index_with { skipped_at.fetch(it, now) }

        Rails.cache.write(skip_key(customer), {overflow:, skipped_at: times}, expires_in: SKIP_TTL)
      end

      # The invoice whose billed set a run could not prove, per (subscription, period, metric). It lives apart from
      # the skip, for as long as the marker: the invoice is the same until a new one is created, so asking the
      # guard again after an hour would only run the plan to find the same mismatch.
      def self.unproven(customer)
        Rails.cache.read(unproven_key(customer)) || {}
      end

      def self.write_unproven(customer, unproven)
        return Rails.cache.delete(unproven_key(customer)) if unproven.empty?

        Rails.cache.write(unproven_key(customer), unproven, expires_in: TTL)
      end

      def self.clear_skip(customer)
        Rails.cache.delete(skip_key(customer))
      end

      def self.clear(customer)
        Rails.cache.delete_multi([key(customer), skip_key(customer)])
      end

      def self.meaningful_change?(previous:, current:)
        changed(previous:, current:).any?
      end

      # The keys of current that are new or whose payers changed: a payer that moved by
      # MEANINGFUL_CHANGE_CENTS or more (one that is new or gone moves from or to 0), or the total of the key
      # moving that much, which several payers each under it can add up to. The total of a key can stay the
      # same while another wallet takes the bucket, which is a change.
      def self.changed(previous:, current:)
        current.select { |key, payers| moved?(previous[key], payers) }
      end

      def self.moved?(before, after)
        return true unless before

        moved_by_payer = (before.keys | after.keys).any? { |code| (after.fetch(code, 0) - before.fetch(code, 0)).abs >= MEANINGFUL_CHANGE_CENTS }

        moved_by_payer || (after.values.sum - before.values.sum).abs >= MEANINGFUL_CHANGE_CENTS
      end

      # Drops the keys that are not in keys from both entries, so a key that stopped overflowing does not
      # stay known at its old amount.
      def self.prune(customer, keys:)
        entries = known(customer)
        return if (entries[:planned].keys + entries[:skipped].keys - keys).empty?

        write(customer, overflow: entries[:planned].slice(*keys)) if entries[:planned].any?
        write_skip(customer, overflow: entries[:skipped].slice(*keys), skipped_at: entries[:skipped_at]) if entries[:skipped].any?
      end

      def self.key(customer)
        "wallet_stamps/readjustments/marker/v#{VERSION}/#{customer.id}"
      end

      def self.unproven_key(customer)
        "wallet_stamps/readjustments/unproven/v#{VERSION}/#{customer.id}"
      end

      def self.skip_key(customer)
        "wallet_stamps/readjustments/skip/v#{VERSION}/#{customer.id}"
      end
    end
  end
end
