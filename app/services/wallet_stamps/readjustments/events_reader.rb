# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The slim read of the walk: one row per stored event of a metric in a period, with no property map
    # and no attribution labels. It reads the events stamped with one of `wallet_codes`, every row of a
    # readjustment (a reversal or a replacement) and the original each of those belongs to, which may
    # carry another code: the walk of a code needs the events moved to it as well. `price_bucket` is the
    # position of the charge filter that bills the event, 0 for the charge's own price.
    class EventsReader < BaseService
      include BilledSql

      Result = BaseResult[:rows]

      Row = Data.define(:transaction_id, :timestamp, :value, :wallet_code, :price_bucket, :enriched_at)

      # watermark: only rows enriched up to it count. billed: the billed set of a wallet-expiration invoice, left out.
      def initialize(organization_id:, code:, external_subscription_id:, wallet_codes:, from:, to:, watermark: nil, price_bucket_conditions: [], billed: [])
        @organization_id = organization_id
        @code = code
        @external_subscription_id = external_subscription_id
        @wallet_codes = wallet_codes
        @from = from
        @to = to
        @watermark = watermark
        @price_bucket_conditions = price_bucket_conditions
        @billed = billed

        super
      end

      def call
        result.rows = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_all(sql).map do |row|
            Row.new(
              transaction_id: row["transaction_id"],
              timestamp: Time.new(row["timestamp"].to_s, in: "UTC"),
              value: BigDecimal(row["decimal_value"].to_s),
              wallet_code: row["wallet_code"],
              price_bucket: row["price_bucket"].to_i,
              enriched_at: Time.new(row["enriched_at"].to_s, in: "UTC")
            )
          end
        end

        result
      end

      private

      attr_reader :organization_id, :code, :external_subscription_id, :wallet_codes, :from, :to, :watermark, :price_bucket_conditions, :billed

      READJUSTMENT_ROWS = "transaction_id LIKE '#{ReadjustmentIds::LIKE_PATTERN}'"

      def sql
        <<~SQL.squish
          SELECT
            transaction_id,
            timestamp,
            decimal_value,
            properties['target_wallet_code'] AS wallet_code,
            #{price_bucket_sql} AS price_bucket,
            enriched_at
          FROM events_enriched FINAL
          WHERE #{scope_conditions.join(" AND ")}
            AND (#{wanted_rows.join(" OR ")})
          ORDER BY timestamp ASC, transaction_id ASC
        SQL
      end

      def scope_conditions(without_billed: false)
        conditions = [
          sanitize_clickhouse_sql(["organization_id = ? AND code = ? AND external_subscription_id = ?", organization_id, code, external_subscription_id]),
          sanitize_clickhouse_sql(["timestamp >= ? AND timestamp <= ?", from, to])
        ]
        conditions << sanitize_clickhouse_sql(["enriched_at <= ?", watermark]) if watermark
        conditions << "NOT (#{billed_condition})" if billed.any? && !without_billed
        conditions
      end

      def wanted_rows
        rows = [READJUSTMENT_ROWS, "transaction_id IN (#{originals_of_readjustments_sql})"]
        rows.unshift(sanitize_clickhouse_sql(["properties['target_wallet_code'] IN (?)", wallet_codes])) if wallet_codes.any?
        rows
      end

      # Leaves the billed set to the main read, which drops a billed original itself: the condition reads
      # `properties` of every row of the period, which this lookup of ids has no other use for.
      def originals_of_readjustments_sql
        <<~SQL.squish
          SELECT replaceRegexpOne(transaction_id, '#{ReadjustmentIds::SUFFIX_REGEX}', '')
          FROM events_enriched
          WHERE #{scope_conditions(without_billed: true).join(" AND ")} AND #{READJUSTMENT_ROWS}
        SQL
      end
    end
  end
end
