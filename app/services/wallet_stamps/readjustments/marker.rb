# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # What the last armed run of a customer saw: the ingestion watermark of the refresh that armed
    # it and the overflow per (subscription, period, metric, code). Losing it costs one empty run.
    class Marker
      TTL = 30.days

      def self.read(customer)
        Rails.cache.read(key(customer)) || {}
      end

      def self.write(customer, overflow:, watermark: nil)
        watermark ||= read(customer)[:watermark]
        Rails.cache.write(key(customer), {watermark:, overflow:}, expires_in: TTL)
      end

      def self.clear(customer)
        Rails.cache.delete(key(customer))
      end

      def self.key(customer)
        "wallet_stamps/readjustments/marker/#{customer.id}"
      end
    end
  end
end
