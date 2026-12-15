# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The units of the billed set of each entry of `billed`, to prove against the units the invoice's fee
    # billed: when they differ, the cut does not describe the events and the period is not planned.
    class BilledUnitsReader < BaseService
      include BilledSql

      Result = BaseResult[:sums]

      def initialize(organization_id:, code:, external_subscription_id:, from:, to:, billed:, price_bucket_conditions: [])
        @organization_id = organization_id
        @code = code
        @external_subscription_id = external_subscription_id
        @from = from
        @to = to
        @billed = billed
        @price_bucket_conditions = price_bucket_conditions

        super
      end

      def call
        row = Events::Stores::Utils::ClickhouseConnection.connection_with_retry { |connection| connection.select_all(sql).first }

        result.sums = billed.each_index.map { BigDecimal(row["billed_#{it}"].to_s) }
        result
      end

      private

      attr_reader :organization_id, :code, :external_subscription_id, :from, :to, :billed, :price_bucket_conditions

      def sql
        sums = billed.each_with_index.map { |group, index| "sumIf(decimal_value, #{billed_group_condition(group)}) AS billed_#{index}" }

        <<~SQL.squish
          SELECT #{sums.join(", ")}
          FROM events_enriched FINAL
          WHERE #{sanitize_clickhouse_sql(["organization_id = ? AND code = ? AND external_subscription_id = ?", organization_id, code, external_subscription_id])}
            AND #{sanitize_clickhouse_sql(["timestamp >= ? AND timestamp <= ?", from, [to, *billed.map { it[:time_cut] }].min])}
        SQL
      end
    end
  end
end
