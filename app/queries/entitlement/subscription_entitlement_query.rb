# frozen_string_literal: true

module Entitlement
  class SubscriptionEntitlementQuery < BaseQuery
    Result = BaseResult[:entitlements]
    Filters = BaseFilters[:subscription_id, :plan_id, :contract_id, :catalog_plan_id, :entitlement_feature_ids, :without_privileges]

    # Owner columns interpolated into the SQL. They only come from this list, never from input.
    OWNERS = {
      subscription: {plan: "plan_id", override: "subscription_id"}.freeze,
      contract: {plan: "catalog_plan_id", override: "contract_id"}.freeze
    }.freeze

    def call
      features_result = ActiveRecord::Base.connection.exec_query(
        feature_sql,
        "subscription_entitlement_features",
        [plan_owner_value, override_owner_value, *(prepare_ids(filters.entitlement_feature_ids) if feature_ids_filter?)]
      )

      features = features_result.map do |row|
        SubscriptionEntitlement.new(row)
      end
      # Callers that only need the rows that grant each feature skip the read of the privileges.
      return features if filters.without_privileges

      plan_entitlement_ids = features.map(&:plan_entitlement_id).compact.uniq
      sub_entitlement_ids = features.map(&:sub_entitlement_id).compact.uniq

      privileges_result = ActiveRecord::Base.connection.exec_query(
        privilege_sql,
        "subscription_entitlement_privileges",
        [prepare_ids(plan_entitlement_ids), prepare_ids(sub_entitlement_ids), override_owner_value]
      )

      removed = Set.new.compare_by_identity
      values = privileges_result.map do |row|
        if ActiveModel::Type::Boolean.new.cast(row.delete("removed"))
          # A removed plan value no longer applies: it has no value, only its plan value.
          SubscriptionEntitlementPrivilege.new(row.merge("value" => nil)).tap { removed << it }
        else
          SubscriptionEntitlementPrivilege.new(row)
        end
      end
      values_by_feature_id = values.group_by(&:entitlement_feature_id)

      features.each do |f|
        f.values_with_removed = values_by_feature_id[f.entitlement_feature_id] || []
        f.removed_privileges, f.privileges = f.values_with_removed.partition { removed.include?(it) }
      end

      features
    end

    private

    def contract_owner?
      if filters.subscription_id.present? && filters.contract_id.present?
        raise ArgumentError, "subscription_id and contract_id are mutually exclusive"
      else
        filters.contract_id.present?
      end
    end

    # An empty list reads no feature, unlike a missing filter.
    def feature_ids_filter?
      !filters.entitlement_feature_ids.nil?
    end

    def owner
      OWNERS.fetch(contract_owner? ? :contract : :subscription)
    end

    def plan_owner_value
      contract_owner? ? filters.catalog_plan_id : filters.plan_id
    end

    def override_owner_value
      contract_owner? ? filters.contract_id : filters.subscription_id
    end

    # The output aliases keep their subscription names (plan_id, subscription_id, sub_entitlement_id)
    # for every owner, because the v1 serializer and services read them.
    def feature_sql
      <<~SQL
        WITH
            plan_entitlements AS (
                SELECT
                    *
                FROM
                    entitlement_entitlements
                WHERE
                    #{owner[:plan]} = $1
                    AND deleted_at IS NULL
            ),
            sub_entitlements AS (
                SELECT
                    *
                FROM
                    entitlement_entitlements
                WHERE
                    #{owner[:override]} = $2
                    AND deleted_at IS NULL
            )
        SELECT
            COALESCE(pe.organization_id, se.organization_id) AS organization_id,
            COALESCE(pe.entitlement_feature_id, se.entitlement_feature_id) AS entitlement_feature_id,
            f.code,
            f.name,
            f.description,
            pe.id AS plan_entitlement_id,
            se.id AS sub_entitlement_id,
            pe.#{owner[:plan]} AS plan_id,
            se.#{owner[:override]} AS subscription_id,
            COALESCE(pe.created_at, se.created_at) AS ordering_date
        FROM
            plan_entitlements pe
            FULL OUTER JOIN sub_entitlements se ON pe.entitlement_feature_id = se.entitlement_feature_id
            JOIN entitlement_features f ON f.id = COALESCE(pe.entitlement_feature_id, se.entitlement_feature_id)
        WHERE
            f.deleted_at IS NULL
            #{"AND f.id = ANY ($3::UUID [])" if feature_ids_filter?}
            AND (
                pe.entitlement_feature_id IS NULL           -- Feature is in sub but not in plan
                OR pe.entitlement_feature_id NOT IN (       -- Feature is in plan but removed from sub
                    SELECT
                        entitlement_feature_id
                    FROM
                        entitlement_subscription_feature_removals
                    WHERE
                        #{owner[:override]} = $2
                        AND entitlement_feature_id IS NOT NULL
                        AND deleted_at IS NULL
                )
            )
        ORDER BY
            #{feature_order}
      SQL
    end

    def privilege_sql
      <<~SQL
        WITH
            plan_values AS (
                SELECT
                    *
                FROM
                    entitlement_entitlement_values
                WHERE
                    deleted_at IS NULL
                    AND entitlement_entitlement_id = ANY ($1::UUID [])
            ),
            sub_values AS (
                SELECT
                    *
                FROM
                    entitlement_entitlement_values
                WHERE
                    deleted_at IS NULL
                    AND entitlement_entitlement_id = ANY ($2::UUID [])
            )
        SELECT
            COALESCE(pv.organization_id, sv.organization_id) AS organization_id,
            p.entitlement_feature_id,
            p.code,
            COALESCE(sv.value, pv.value) AS value,
            pv.value AS plan_value,
            sv.value AS subscription_value,
            p.name,
            p.value_type,
            p.config,
            COALESCE(pv.created_at, sv.created_at) AS ordering_date,
            pv.entitlement_entitlement_id AS plan_entitlement_id,
            sv.entitlement_entitlement_id AS sub_entitlement_id,
            pv.id AS plan_entitlement_value_id,
            sv.id AS sub_entitlement_value_id,
            #{removed_column} AS removed
        FROM
            plan_values pv
            FULL OUTER JOIN sub_values sv ON pv.entitlement_privilege_id = sv.entitlement_privilege_id
            JOIN entitlement_privileges p ON p.id = COALESCE(pv.entitlement_privilege_id, sv.entitlement_privilege_id)
        WHERE
            p.deleted_at IS NULL
            AND (
                pv.entitlement_privilege_id IS NULL           -- Privilege is in sub but not in plan
                OR pv.entitlement_privilege_id NOT IN (       -- Privilege is in plan but removed from sub
                    #{privilege_removals_sql}
                )
                #{kept_removed_plan_values}
            )
        ORDER BY
            #{privilege_order}
      SQL
    end

    def privilege_removals_sql
      <<~SQL.strip
        SELECT
            entitlement_privilege_id
        FROM
            entitlement_subscription_feature_removals
        WHERE
            #{owner[:override]} = $3
            AND entitlement_privilege_id IS NOT NULL
            AND deleted_at IS NULL
      SQL
    end

    # A contract keeps the catalog plan values it removed, flagged `removed`, so that the v2 render can list them.
    # A removed value with a contract value is dropped, as for subscriptions, which never flag one.
    def removed_column
      if contract_owner?
        "COALESCE(pv.entitlement_privilege_id IN (#{privilege_removals_sql}), FALSE)"
      else
        "FALSE"
      end
    end

    # Keeps in the result the plan values removed for a contract, without a contract value.
    def kept_removed_plan_values
      contract_owner? ? "OR sv.id IS NULL" : ""
    end

    # Subscriptions keep the order of their v1 body. Contracts list the newest first, ties by id, as
    # Feature#ordered_privileges: an entitlement by the plan or contract row that grants it, a privilege by itself.
    def feature_order
      contract_owner? ? "ordering_date DESC, COALESCE(pe.id, se.id) ASC" : "ordering_date"
    end

    def privilege_order
      contract_owner? ? "p.created_at DESC, p.id ASC" : "ordering_date"
    end

    def prepare_ids(ids)
      "{#{ids.map { ActiveRecord::Base.connection.quote_string(it) }.join(",")}}"
    end
  end
end
