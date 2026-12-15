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

        {planned: entries.dig(key(customer), :overflow) || {}, skipped: entries.dig(skip_key(customer), :overflow) || {}}
      end

      def self.write(customer, overflow:)
        Rails.cache.write(key(customer), {overflow:}, expires_in: TTL)
      end

      def self.read_skip(customer)
        Rails.cache.read(skip_key(customer)) || {}
      end

      def self.write_skip(customer, overflow:)
        Rails.cache.write(skip_key(customer), {overflow:}, expires_in: SKIP_TTL)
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

      def self.changed(previous:, current:)
        current.select { |key, cents| !previous.key?(key) || (cents - previous[key]).abs >= MEANINGFUL_CHANGE_CENTS }
      end

      def self.key(customer)
        "wallet_stamps/readjustments/marker/#{customer.id}"
      end

      def self.skip_key(customer)
        "wallet_stamps/readjustments/skip/#{customer.id}"
      end
    end
  end
end
