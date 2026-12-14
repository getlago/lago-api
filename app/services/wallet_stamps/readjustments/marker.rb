# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The overflow per (subscription, period, metric, code) the last run of a customer planned against,
    # or decided to skip, and the ingestion watermark of the refresh that run read. Only a run writes
    # it, after its plan: an overflow whose run never happened or died is still unplanned here.
    # Losing it costs one empty run.
    class Marker
      TTL = 30.days
      # What an event can cost is not known to a refresh, so a move of the overflow smaller than a
      # currency unit is taken for the rounding of the allocator's running total.
      MEANINGFUL_CHANGE_CENTS = 100

      def self.read(customer)
        Rails.cache.read(key(customer)) || {}
      end

      def self.write(customer, overflow:, watermark: nil)
        Rails.cache.write(key(customer), {watermark:, overflow:}, expires_in: TTL)
      end

      def self.clear(customer)
        Rails.cache.delete(key(customer))
      end

      def self.meaningful_change?(previous:, current:)
        current.any? { |key, cents| !previous.key?(key) || (cents - previous[key]).abs >= MEANINGFUL_CHANGE_CENTS }
      end

      def self.key(customer)
        "wallet_stamps/readjustments/marker/#{customer.id}"
      end
    end
  end
end
