# frozen_string_literal: true

module RealtimeUsage
  module Reports
    # The usage buckets of an organization on the product pipeline: one row per contract, product,
    # set of matched filters and bucket. Its events never reach the subscription buckets, so a
    # report reads this table alone.
    class ProductSource
      include BucketReads

      def initialize(organization:, window:, external_customer_id: nil, external_contract_id: nil)
        @organization = organization
        @window = window
        @external_customer_id = external_customer_id
        @external_contract_id = external_contract_id
      end

      def model
        Clickhouse::ProductUsageBucket
      end

      def entity_column
        :contract_id
      end

      def item_column
        :product_id
      end

      def scope
        scope = model
          .where(organization_id: organization.id, is_deleted: 0)
          .where("bucket >= ? AND bucket < ?", window.start_time, window.end_time)

        scope = scope.where(customer_id: customer_ids) if external_customer_id
        scope = scope.where(contract_id: contract_ids) if external_contract_id
        scope
      end

      def dimension_key(codes)
        matched_filter_ids = with_retry do
          scope.where(code: codes).where.not(matched_filter_ids: "").distinct.pluck(:matched_filter_ids)
        end

        ProductDimensionKey.build(organization:, matched_filter_ids:)
      end

      # An event lands in every product of its contract that reads its metric, so one product is
      # read per contract, metric and bucket. Products are ranked over the whole window, the one
      # splitting the usage the finest first, then the smallest id, so a bucket only moves to
      # another product when the first one has no rows there: a product swapped or added within
      # the window keeps the buckets it was read on. A rank per bucket would move ties between
      # products, splitting the same usage under other dimensions and adding up their maxes.
      def read_items_condition(metric_scope)
        ranks = metric_scope
          .group(:code, :contract_id, :product_id)
          .select("code, contract_id, product_id, uniqExact(matched_filter_ids, grouped_by) AS dimensions")
          .to_sql
        present = metric_scope.group(:bucket, :code, :contract_id, :product_id).select("bucket, code, contract_id, product_id").to_sql

        read_products = <<~SQL.squish
          SELECT bucket, code, contract_id, argMin(product_id, (-toInt64(dimensions), product_id))
          FROM (#{present}) AS present
          INNER JOIN (#{ranks}) AS ranks USING (code, contract_id, product_id)
          GROUP BY bucket, code, contract_id
        SQL

        "(bucket, code, contract_id, product_id) IN (#{read_products})"
      end

      private

      attr_reader :organization, :window, :external_customer_id, :external_contract_id

      def customer_ids
        @customer_ids ||= Customer.with_discarded.where(organization:, external_id: external_customer_id).ids
      end

      # Contracts are never deleted, and a replacement keeps the external id, so the filter
      # matches every contract that carried it, whatever its status.
      def contract_ids
        @contract_ids ||= Contract.where(organization:, external_id: external_contract_id).ids
      end
    end
  end
end
