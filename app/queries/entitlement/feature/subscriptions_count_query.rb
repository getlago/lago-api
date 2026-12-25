# frozen_string_literal: true

module Entitlement
  class Feature
    class SubscriptionsCountQuery < BaseQuery
      Result = BaseResult[:features]
      Filters = BaseFilters[:feature_ids]

      def call
        result = ActiveRecord::Base.connection.exec_query(
          subscriptions_count_query
        )

        result.each_with_object({}) do |row, hash|
          hash[row["feature_id"]] = row["count"]
        end
      end

      private

      def subscriptions_count_query
        ActiveRecord::Base.sanitize_sql_array([
          subscriptions_count_sql,
          filters.feature_ids,
          organization.id,
          filters.feature_ids
        ])
      end

      def subscriptions_count_sql
        <<~SQL
          WITH
            plan_features AS (
              SELECT
                plan_id,
                entitlement_feature_id
              FROM
                entitlement_entitlements
              WHERE
                plan_id IS NOT NULL
                AND deleted_at IS NULL
                AND entitlement_feature_id IN (?)
            ),
            eligible_subscriptions AS NOT MATERIALIZED (
              SELECT subscriptions.id, COALESCE(plans.parent_id, plans.id) AS plan_id
              FROM subscriptions
              JOIN plans ON plans.id = subscriptions.plan_id
              WHERE subscriptions.organization_id = ?
                AND plans.organization_id = subscriptions.organization_id
                AND plans.deleted_at IS NULL
                AND subscriptions.status IN (0, 1)
            ),
            plan_subscriptions AS (
              SELECT plan_id, COUNT(*) AS count
              FROM eligible_subscriptions
              GROUP BY plan_id
            ),
            feature_counts AS (
              -- Start with the shared plan counts, then adjust only the subscriptions with overrides.
              SELECT plan_features.entitlement_feature_id, plan_subscriptions.count
              FROM plan_features
              JOIN plan_subscriptions USING (plan_id)

              UNION ALL

              SELECT removals.entitlement_feature_id, -1
              FROM entitlement_subscription_feature_removals AS removals
              JOIN eligible_subscriptions ON eligible_subscriptions.id = removals.subscription_id
              JOIN plan_features ON plan_features.plan_id = eligible_subscriptions.plan_id
                AND plan_features.entitlement_feature_id = removals.entitlement_feature_id
              WHERE removals.deleted_at IS NULL

              UNION ALL

              SELECT grants.entitlement_feature_id, 1
              FROM entitlement_entitlements AS grants
              JOIN eligible_subscriptions ON eligible_subscriptions.id = grants.subscription_id
              WHERE grants.deleted_at IS NULL
                AND grants.entitlement_feature_id IN (?)
                AND NOT EXISTS (
                  SELECT 1 FROM plan_features
                  WHERE plan_features.plan_id = eligible_subscriptions.plan_id
                    AND plan_features.entitlement_feature_id = grants.entitlement_feature_id
                )
            )
          SELECT entitlement_feature_id AS feature_id, SUM(count)::bigint AS count
          FROM feature_counts
          GROUP BY entitlement_feature_id
          HAVING SUM(count) > 0
        SQL
      end
    end
  end
end
