# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The slim read of the walk: one row per stored event of a metric in a period, with no property map
    # and no attribution labels. It reads the events stamped with one of `wallet_codes`, every row of a
    # readjustment (a reversal or a replacement) and the original each of those belongs to, which may
    # carry another code: the walk of a code needs the events moved to it as well. `price_bucket` is the
    # position of the charge filter that bills the event, 0 for the charge's own price.
    class EventsReader < BaseService
      include Events::Stores::Utils::ClickhouseSqlHelpers

      Result = BaseResult[:rows]

      Row = Data.define(:transaction_id, :timestamp, :value, :wallet_code, :price_bucket)

      # watermark: only rows enriched up to it count.
      def initialize(organization_id:, code:, external_subscription_id:, wallet_codes:, from:, to:, watermark: nil, price_bucket_conditions: [])
        @organization_id = organization_id
        @code = code
        @external_subscription_id = external_subscription_id
        @wallet_codes = wallet_codes
        @from = from
        @to = to
        @watermark = watermark
        @price_bucket_conditions = price_bucket_conditions

        super
      end

      def call
        result.rows = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_all(sql).map do |row|
            Row.new(
              transaction_id: row["transaction_id"],
              timestamp: ActiveSupport::TimeZone["UTC"].parse(row["timestamp"].to_s),
              value: BigDecimal(row["decimal_value"].to_s),
              wallet_code: row["wallet_code"],
              price_bucket: row["price_bucket"].to_i
            )
          end
        end

        result
      end

      private

      attr_reader :organization_id, :code, :external_subscription_id, :wallet_codes, :from, :to, :watermark, :price_bucket_conditions

      READJUSTMENT_ROWS = "transaction_id LIKE '%-wallet-readjustment-%'"

      def sql
        <<~SQL.squish
          SELECT
            transaction_id,
            timestamp,
            decimal_value,
            properties['target_wallet_code'] AS wallet_code,
            #{price_bucket_sql} AS price_bucket
          FROM events_enriched FINAL
          WHERE #{scope_conditions.join(" AND ")}
            AND (#{wanted_rows.join(" OR ")})
          ORDER BY timestamp ASC, transaction_id ASC
        SQL
      end

      def scope_conditions
        conditions = [
          sanitize_clickhouse_sql(["organization_id = ? AND code = ? AND external_subscription_id = ?", organization_id, code, external_subscription_id]),
          sanitize_clickhouse_sql(["timestamp >= ? AND timestamp <= ?", from, to])
        ]
        conditions << sanitize_clickhouse_sql(["enriched_at <= ?", watermark]) if watermark
        conditions
      end

      def wanted_rows
        rows = [READJUSTMENT_ROWS, "transaction_id IN (#{originals_of_readjustments_sql})"]
        rows.unshift(sanitize_clickhouse_sql(["properties['target_wallet_code'] IN (?)", wallet_codes])) if wallet_codes.any?
        rows
      end

      def originals_of_readjustments_sql
        <<~SQL.squish
          SELECT replaceRegexpOne(transaction_id, '-wallet-readjustment-(reversal|replacement)$', '')
          FROM events_enriched
          WHERE #{scope_conditions.join(" AND ")} AND #{READJUSTMENT_ROWS}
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
