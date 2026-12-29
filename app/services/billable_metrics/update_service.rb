# frozen_string_literal: true

module BillableMetrics
  class UpdateService < BaseService
    Result = BaseResult[:billable_metric]

    # Fields that stop being editable once a plan or a product, kept or discarded, uses the metric.
    LOCKED_FIELDS = %i[
      code aggregation_type weighted_interval field_name recurring rounding_function rounding_precision expression
    ].freeze
    BLANK_AS_NIL_FIELDS = %i[field_name expression].freeze

    # v1 and GraphQL ignore changes to the locked fields; native v2 refuses them with
    # `reject_locked_changes: true`.
    def initialize(billable_metric:, params:, reject_locked_changes: false)
      @billable_metric = billable_metric
      @params = params
      @reject_locked_changes = reject_locked_changes

      super
    end

    activity_loggable(
      action: "billable_metric.updated",
      record: -> { billable_metric }
    )

    def call
      return result.not_found_failure!(resource: "billable_metric") unless billable_metric

      if params.key?(:aggregation_type) &&
          params[:aggregation_type]&.to_sym == :custom_agg &&
          !organization&.custom_aggregation
        return result.forbidden_failure!
      end

      billable_metric.with_lock do
        lock_code = if billable_metric.attached_to_plan?
          "attached_to_plan"
        elsif billable_metric.attached_to_product?
          "attached_to_product"
        end

        if lock_code && reject_locked_changes && locked_changes.any?
          return result.validation_failure!(errors: locked_changes.index_with { [lock_code] })
        end

        billable_metric.name = params[:name] if params.key?(:name)
        billable_metric.description = params[:description] if params.key?(:description)

        if params.key?(:filters)
          BillableMetricFilters::CreateOrUpdateBatchService.call(
            billable_metric:,
            filters_params: params[:filters].map { |f| f.to_h.with_indifferent_access }
          ).raise_if_error!
        end

        unless lock_code
          billable_metric.code = params[:code] if params.key?(:code)
          billable_metric.aggregation_type = params[:aggregation_type]&.to_sym if params.key?(:aggregation_type)
          billable_metric.weighted_interval = params[:weighted_interval]&.to_sym if params.key?(:weighted_interval)
          billable_metric.field_name = params[:field_name] if params.key?(:field_name)
          billable_metric.recurring = params[:recurring] if params.key?(:recurring)
          billable_metric.rounding_function = params[:rounding_function] if params.key?(:rounding_function)
          billable_metric.rounding_precision = params[:rounding_precision] if params.key?(:rounding_precision)
          billable_metric.expression = params[:expression] if params.key?(:expression)

          if params.key?(:expression) || params.key?(:field_name)
            BillableMetrics::ExpressionCacheService.expire_cache(organization.id, billable_metric.code)
          end
        end

        billable_metric.save!
      end

      SendWebhookJob.perform_after_commit("billable_metric.updated", billable_metric)

      result.billable_metric = billable_metric
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, "index_billable_metrics_on_organization_id_and_code" => :code)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :billable_metric, :params, :reject_locked_changes

    delegate :organization, to: :billable_metric

    # Cast as the column would, so that a client sending back the current values is not refused.
    # A blank property or expression is stored as either nil or "", so the two compare equal.
    def locked_changes
      @locked_changes ||= LOCKED_FIELDS.select do |field|
        next false unless params.key?(field)

        sent = BillableMetric.type_for_attribute(field).cast(params[field])
        stored = billable_metric.public_send(field)
        sent, stored = sent.presence, stored.presence if BLANK_AS_NIL_FIELDS.include?(field)

        sent != stored
      end
    end
  end
end
