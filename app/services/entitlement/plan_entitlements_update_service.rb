# frozen_string_literal: true

module Entitlement
  class PlanEntitlementsUpdateService < BaseService
    include ::Entitlement::Concerns::CreateOrUpdateConcern
    include ::Entitlement::Concerns::OwnerLockConcern
    include ::Entitlement::Concerns::EntryPathConcern
    include ::Entitlement::Concerns::EntitlementLimitsConcern

    Result = BaseResult[:entitlements, :failed_field]

    # NOTE: replace_values replaces the values of each feature of the body, dropping the privileges left out (all of
    #       them on an empty map), while a partial call keeps the other features of the plan: one feature is edited
    #       at a time without touching the others.
    def initialize(organization:, plan:, entitlements_params:, partial:, send_webhook: true, replace_values: false)
      @organization = organization
      @plan = plan
      @entitlements_params = entitlements_params.to_h.with_indifferent_access
      @partial = partial
      @send_webhook = send_webhook
      @replace_values = replace_values
      super
    end

    # NOTE: send_webhook gates the activity log too: both represent the same plan.updated event.
    #       It is set to false when invoked from the plan create/update mutations, where the plan
    #       service already emits the plan event, to avoid duplicates.
    #       A catalog plan gets no plan.updated event: with the entitlement_events flag, each entitlement it changes
    #       gets its own activity log and webhook, and without it nothing is sent.
    activity_loggable(
      action: "plan.updated",
      record: -> { plan },
      condition: -> { send_webhook && !catalog_plan? }
    )

    def call
      ActiveRecord::Base.transaction do
        lock_plan!(plan)
        @features_by_code = lock_features!(entitlements_params.keys)
        baseline = catalog_plan_counts if catalog_plan?
        refuse_oversized_replace!(baseline) if catalog_plan? && !partial?
        stored_before = stored_values_by_entitlement_id if catalog_plan?
        rendered_before = rendered_values_by_entitlement_id if render_entitlement_changes?
        delete_missing_entitlements unless partial?
        update_entitlements
        check_catalog_plan_limits!(baseline) if catalog_plan?
        track_entitlement_changes(stored_before, rendered_before) if catalog_plan?
      end

      # NOTE: The webhook is sent even if no changes were made to the plan
      SendWebhookJob.perform_after_commit("plan.updated", plan) if send_webhook && !catalog_plan?

      # A legacy plan keeps its unordered relation, as before catalog plans existed.
      result.entitlements = if catalog_plan?
        plan.entitlements.includes(:catalog_plan, :feature, values: :privilege).newest_first.reload
      else
        plan.entitlements.includes(:feature, values: :privilege).reload
      end
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, plan_unique_indexes(plan))
    end

    private

    attr_reader :organization, :plan, :entitlements_params, :partial, :send_webhook, :features_by_code, :replace_values
    alias_method :partial?, :partial
    alias_method :replace_values?, :replace_values

    def catalog_plan?
      plan.is_a?(CatalogPlan)
    end

    def owner_attributes
      catalog_plan? ? {catalog_plan: plan} : {plan:}
    end

    # The per-entitlement events of a catalog plan are behind the entitlement_events flag.
    def entitlement_events?
      catalog_plan? && organization.feature_flag_enabled?(:entitlement_events)
    end

    # The logs and the webhooks render every entitlement of the plan before and after the call, so they are only
    # built when one of them can be sent.
    def render_entitlement_changes?
      entitlement_events? && (Utils::ActivityLog.available? || send_entitlement_webhooks?)
    end

    # The jobs are enqueued in one bulk push, which skips the endpoint check of SendWebhookJob.perform_later.
    def send_entitlement_webhooks?
      return @send_entitlement_webhooks if defined?(@send_entitlement_webhooks)

      @send_entitlement_webhooks = organization.webhook_endpoints.exists?
    end

    # The stored values of each kept entitlement of the plan, by privilege id, in two queries: enough to
    # find the entitlements a call changed, without rendering them. A legacy boolean is read as a word, so that the
    # backfill rewriting it during the call is not a change.
    def stored_values_by_entitlement_id
      values = EntitlementValue.where(entitlement: plan.entitlements)
        .joins("LEFT JOIN #{Privilege.table_name} ON #{Privilege.table_name}.id = #{EntitlementValue.table_name}.entitlement_privilege_id")
        .pluck(:entitlement_entitlement_id, :entitlement_privilege_id, :value, "#{Privilege.table_name}.value_type")
        .group_by(&:first)
        .transform_values do |rows|
          rows.to_h { |_, privilege_id, value, value_type| [privilege_id, EntitlementValue.read_value(value, value_type)] }
        end

      plan.entitlements.pluck(:id).index_with { values.fetch(it, {}) }
    end

    # The values of the kept entitlements of the plan, as their activity log renders them.
    def rendered_values_by_entitlement_id
      plan.entitlements.includes(:catalog_plan, :feature, values: :privilege).to_h do |entitlement|
        [entitlement.id, ::V2::PlanEntitlementSerializer.new(entitlement).serialize[:values]]
      end
    end

    # An entitlement added, discarded or whose stored values changed. Its values are its content, so a kept one is
    # touched to tell API and webhook clients through its updated_at; a discarded one got it from the discard.
    def track_entitlement_changes(stored_before, rendered_before)
      stored_after = stored_values_by_entitlement_id
      changed_ids = (stored_before.keys | stored_after.keys).reject { stored_before[it] == stored_after[it] }
      return if changed_ids.empty?

      Entitlement.where(id: changed_ids).touch_all # rubocop:disable Rails/SkipsModelValidations
      send_entitlement_events(changed_ids, rendered_before) if rendered_before
    end

    # One activity log and one webhook per changed entitlement, with the values before and after. Each log gets its
    # render from here, where the values are preloaded, so that it does not serialize the entitlement on its own after
    # the commit.
    def send_entitlement_events(changed_ids, values_before)
      entitlements = Entitlement.with_discarded.where(id: changed_ids)
        .includes(:catalog_plan, :feature, values: :privilege).newest_first

      webhook_jobs = entitlements.filter_map do |entitlement|
        render = ::V2::PlanEntitlementSerializer.new(entitlement).serialize
        before = values_before[entitlement.id]
        after = entitlement.discarded? ? nil : render[:values]
        next if before == after
        action = if before.nil?
          "created"
        elsif after.nil?
          "deleted"
        else
          "updated"
        end

        if Utils::ActivityLog.available?
          Utils::ActivityLog.produce_after_commit(
            entitlement, "plan_entitlement.#{action}",
            changes: {"values" => [before, after]},
            # A dropped entitlement is logged with its deletion time and the values it had: they are discarded with it.
            activity_object: (action == "deleted") ? render.merge(values: before) : render
          )
        end
        next unless send_entitlement_webhooks?

        webhook_args = ["plan_entitlement.#{action}", entitlement]
        # The values of a dropped entitlement are discarded with it: its webhook gets the ones it had before.
        webhook_args << {values: before} if action == "deleted"
        SendWebhookJob.new(*webhook_args)
      end

      after_commit { ApplicationJob.perform_all_later(webhook_jobs) } if webhook_jobs.any?
    end

    # The kept entitlements of the plan and the kept values of each, by feature code, read in SQL.
    def catalog_plan_counts
      values = EntitlementValue
        .where(entitlement_entitlement_id: plan.entitlements.select(:id))
        .joins(entitlement: :feature)
        .group("#{Feature.table_name}.code")
        .count

      {entitlements: plan.entitlements.count, values:}
    end

    # A full replace leaves exactly the features of its body, so an oversized one is refused before
    # any write. A partial write and the values are checked on the state after the write.
    def refuse_oversized_replace!(baseline)
      count = entitlements_params.size
      if count > MAX_ENTITLEMENTS && count > baseline[:entitlements]
        result.single_validation_failure!(
          field: :base, error_code: "too_many_entitlements", meta: {max_items: MAX_ENTITLEMENTS}
        ).raise_if_error!
      end
    end

    # Counts the state after the write: a partial write and the values are checked there.
    def check_catalog_plan_limits!(baseline)
      check_entitlement_limits!(baseline, catalog_plan_counts, entitlements_params.keys)
    end

    def delete_missing_entitlements
      missing = plan.entitlements.joins(:feature).where.not(feature: {code: entitlements_params.keys})
      EntitlementValue.where(entitlement: missing).discard_all!
      missing.discard_all!
    end

    # A full replace keeps the values of a feature given without any, as it always did; replace_values drops them.
    def delete_missing_entitlement_values(entitlement, privilege_values)
      if privilege_values.blank?
        entitlement.values.discard_all! if replace_values?
      else
        entitlement.values.joins(:privilege).where.not(privilege: {code: privilege_values.keys}).discard_all!
      end
    end

    def update_entitlements
      return if entitlements_params.blank?

      entitlements_by_feature_id = plan.entitlements
        .where(entitlement_feature_id: features_by_code.values.map(&:id))
        .includes(:values)
        .index_by(&:entitlement_feature_id)

      entitlements_params.each do |feature_code, privilege_values|
        path = :"entitlements.#{feature_code}"
        feature = features_by_code[feature_code] || not_found_at!(path, "feature")
        validate_privilege_values_shape!(path, privilege_values)

        # Find existing entitlement or create new one
        entitlement = entitlements_by_feature_id[feature.id]

        if entitlement.nil?
          entitlement = Entitlement.create!(organization:, feature:, **owner_attributes)
        elsif !partial? || replace_values?
          delete_missing_entitlement_values(entitlement, privilege_values)
        end

        update_entitlement_values(entitlement, feature, privilege_values, path)
      end
    end

    # The privilege values of a feature are a map of privilege codes to values. A legacy plan also reads a blank value
    # (null, "" or []) as no values, as it always did; a catalog plan refuses it.
    def validate_privilege_values_shape!(path, privilege_values)
      return if privilege_values.is_a?(Hash) || (privilege_values.blank? && !catalog_plan?)

      result.single_validation_failure!(field: path, error_code: "value_is_invalid").raise_if_error!
    end

    def update_entitlement_values(entitlement, feature, privilege_values, feature_path)
      return if privilege_values.blank?

      privilege_values.each do |privilege_code, value|
        path = :"#{feature_path}.#{privilege_code}"
        privilege = feature.privileges.find { it.code == privilege_code } || not_found_at!(path, "privilege")
        value = validate_value(value, privilege, path:)
        entitlement_value = entitlement.values.find { it.entitlement_privilege_id == privilege.id }

        # GraphQL clients of a catalog plan read every value failure on <privilege>_privilege_value, as validate_value
        # names it. A legacy plan keeps privilege.value for v1 and the plan mutations.
        value_field = :"#{privilege.code}_privilege_value" if catalog_plan?
        save_value_at!(path, value_field:) do
          if entitlement_value
            # A value equal once cast keeps its stored form: rewriting a legacy "t" as "true" would be a change.
            unless Utils::Entitlement.same_value?(privilege.value_type, entitlement_value.read_attribute(:value), value)
              entitlement_value.update!(value:)
            end
          else
            EntitlementValue.create!(organization:, entitlement:, privilege:, value:)
          end
        end
      end
    end
  end
end
