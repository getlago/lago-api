# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The slim read of the walk: one row per stored event of a metric in a period that carries a wallet
    # code, with no property map and no attribution labels. `price_bucket` is the position of the
    # charge filter that bills the event, 0 for the charge's own price.
    class EventsReader < BaseService
      include Events::Stores::Utils::ClickhouseSqlHelpers

      Result = BaseResult[:rows]

      Row = Data.define(:transaction_id, :timestamp, :value, :wallet_code, :price_bucket)

      # after: events at or before it are already billed. watermark: only rows enriched up to it count.
      def initialize(organization_id:, code:, external_subscription_id:, from:, to:, after: nil, watermark: nil, price_bucket_conditions: [])
        @organization_id = organization_id
        @code = code
        @external_subscription_id = external_subscription_id
        @from = from
        @to = to
        @after = after
        @watermark = watermark
        @price_bucket_conditions = price_bucket_conditions

        super
      end

      def call
        result.rows = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_all(sql).map do |row|
            Row.new(
              transaction_id: row["transaction_id"],
              timestamp: row["timestamp"],
              value: BigDecimal(row["decimal_value"].to_s),
              wallet_code: row["wallet_code"],
              price_bucket: row["price_bucket"].to_i
            )
          end
        end

        result
      end

      private

      attr_reader :organization_id, :code, :external_subscription_id, :from, :to, :after, :watermark, :price_bucket_conditions

      def sql
        conditions = [
          sanitize_clickhouse_sql(["organization_id = ? AND code = ? AND external_subscription_id = ?", organization_id, code, external_subscription_id]),
          sanitize_clickhouse_sql(["timestamp >= ? AND timestamp <= ?", from, to]),
          "properties['target_wallet_code'] != ''"
        ]
        conditions << sanitize_clickhouse_sql(["timestamp > ?", after]) if after
        conditions << sanitize_clickhouse_sql(["enriched_at <= ?", watermark]) if watermark

        <<~SQL.squish
          SELECT
            transaction_id,
            timestamp,
            decimal_value,
            properties['target_wallet_code'] AS wallet_code,
            #{price_bucket_sql} AS price_bucket
          FROM events_enriched FINAL
          WHERE #{conditions.join(" AND ")}
          ORDER BY timestamp ASC, transaction_id ASC
        SQL
      end

      def price_bucket_sql
        return "0" if price_bucket_conditions.empty?

        branches = price_bucket_conditions.each_with_index.map { |condition, index| "#{condition}, #{index + 1}" }
        "multiIf(#{branches.join(", ")}, 0)"
      end
    end
  end
end
