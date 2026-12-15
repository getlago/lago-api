# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The SQL of the billed set of a period: the events a wallet-expiration invoice already billed, which are
    # never read or moved. The including reader has `billed` (one entry per charge filter and wallet code
    # of the invoice's fees: price_bucket, wallet_code, time_cut, ingestion_cut) and `price_bucket_conditions`.
    module BilledSql
      include Events::Stores::Utils::ClickhouseSqlHelpers

      private

      def billed_condition
        billed.map { "(#{billed_group_condition(it)})" }.join(" OR ")
      end

      def billed_group_condition(group)
        [
          "#{price_bucket_sql} = #{Integer(group[:price_bucket])}",
          sanitize_clickhouse_sql(["properties['target_wallet_code'] = ?", group[:wallet_code].to_s]),
          sanitize_clickhouse_sql(["timestamp <= ? AND enriched_at <= ?", group[:time_cut], group[:ingestion_cut]])
        ].join(" AND ")
      end

      def price_bucket_sql
        return "0" if price_bucket_conditions.empty?

        branches = price_bucket_conditions.each_with_index.map { |condition, index| "#{condition}, #{index + 1}" }
        "multiIf(#{branches.join(", ")}, 0)"
      end
    end
  end
end
