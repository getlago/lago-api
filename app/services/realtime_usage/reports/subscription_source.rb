# frozen_string_literal: true

module RealtimeUsage
  module Reports
    # The usage buckets of an organization billed through subscriptions: the rows a report reads,
    # the entity its usage is aggregated per, the item counted inside it and what names its
    # dimensions.
    class SubscriptionSource
      include BucketReads

      def initialize(organization:, window:, external_customer_id: nil, external_subscription_id: nil)
        @organization = organization
        @window = window
        @external_customer_id = external_customer_id
        @external_subscription_id = external_subscription_id
      end

      def model
        Clickhouse::UsageBucket
      end

      def entity_column
        :subscription_id
      end

      def item_column
        :charge_id
      end

      # The sink tombstones a row it has retracted, which the engine only drops on a merge, so
      # every read leaves the deleted rows out itself.
      def scope
        scope = model
          .where(organization_id: organization.id, is_deleted: 0)
          .where("bucket >= ? AND bucket < ?", window.start_time, window.end_time)

        scope = scope.where(customer_id: customer_ids) if external_customer_id
        scope = scope.where(subscription_id: subscription_ids) if external_subscription_id
        scope
      end

      # Only the filters with usage in the window are loaded, which bounds the lookup by what was
      # counted rather than by every filter of the organization.
      def dimension_key(codes)
        charge_filter_ids = with_retry do
          scope.where(code: codes).where.not(charge_filter_id: "").distinct.pluck(:charge_filter_id)
        end

        DimensionKey.build(organization:, charge_filter_ids:)
      end

      # The charges of one metric on a subscription each read every event of the metric, but can
      # split them on different dimensions: one per region, another not at all. Adding them up
      # would count the events twice, and keeping the biggest per dimension would count the
      # filtered ones twice, so a single charge is read per subscription, metric and plan.
      #
      # It is the charge splitting the usage the finest, then the smallest id, ranked before any
      # dimension filter, so every read of a report splits the usage the same way. The pick is
      # made per plan: a plan override moves a subscription to a new plan and new charges without
      # changing its id, and each half of the window keeps the charges it was read on. Picking per
      # bucket would do the same with a set one tuple per bucket, which makes the reads far slower.
      def read_items_condition(metric_scope)
        per_charge = metric_scope
          .group(:code, :subscription_id, :plan_id, :charge_id)
          .select("code, subscription_id, plan_id, charge_id, uniqExact(charge_filter_id, grouped_by) AS dimensions")
          .to_sql

        read_charges = <<~SQL.squish
          SELECT code, subscription_id, plan_id, argMin(charge_id, (-toInt64(dimensions), charge_id))
          FROM (#{per_charge})
          GROUP BY code, subscription_id, plan_id
        SQL

        "(code, subscription_id, plan_id, charge_id) IN (#{read_charges})"
      end

      private

      attr_reader :organization, :window, :external_customer_id, :external_subscription_id

      # Deleted customers and terminated subscriptions keep their buckets, so a filter matches
      # every record its external id named.
      def customer_ids
        @customer_ids ||= Customer.with_discarded.where(organization:, external_id: external_customer_id).ids
      end

      def subscription_ids
        @subscription_ids ||= organization.subscriptions.where(external_id: external_subscription_id).ids
      end
    end
  end
end
