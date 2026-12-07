# frozen_string_literal: true

module BillableMetrics
  class UpdateService < BaseService
    Result = BaseResult[:billable_metric]

    # Fields that stop being editable once the metric is attached to a plan. The aggregation type
    # is also locked once a product, kept or discarded, references the metric.
    LOCKED_FIELDS = %i[
      code aggregation_type weighted_interval field_name recurring rounding_function rounding_precision expression
    ].freeze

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
        attached_to_plan = billable_metric.attached_to_plan?
        attached_to_product = billable_metric.attached_to_product?

        if attached_to_plan && reject_locked_changes && locked_changes.any?
          return result.validation_failure!(errors: locked_changes.index_with { ["attached_to_plan"] })
        end

        if attached_to_product && reject_locked_changes && locked_changes.include?(:aggregation_type)
          return result.single_validation_failure!(field: :aggregation_type, error_code: "attached_to_product")
        end

        billable_metric.name = params[:name] if params.key?(:name)
        billable_metric.description = params[:description] if params.key?(:description)

        if params.key?(:filters)
          BillableMetricFilters::CreateOrUpdateBatchService.call(
            billable_metric:,
            filters_params: params[:filters].map { |f| f.to_h.with_indifferent_access }
          ).raise_if_error!
        end

        # NOTE: Only name and description are editable if billable metric
        #       is attached to a plan, and the aggregation type is kept once a product references it
        unless attached_to_plan
          billable_metric.code = params[:code] if params.key?(:code)
          if params.key?(:aggregation_type) && !attached_to_product
            billable_metric.aggregation_type = params[:aggregation_type]&.to_sym
          end
          billable_metric.weighted_interval = params[:weighted_interval]&.to_sym if params.key?(:weighted_interval)
          billable_metric.field_name = params[:field_name] if params.key?(:field_name)
          billable_metric.recurring = params[:recurring] if params.key?(:recurring)
          billable_metric.rounding_function = params[:rounding_function] if params.key?(:rounding_function)
          billable_metric.rounding_precision = params[:rounding_precision] if params.key?(:rounding_precision)
          billable_metric.weighted_interval = params[:weighted_interval]&.to_sym if params.key?(:weighted_interval)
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
    def locked_changes
      @locked_changes ||= LOCKED_FIELDS.select do |field|
        params.key?(field) && BillableMetric.type_for_attribute(field).cast(params[field]) != billable_metric.public_send(field)
      end
    end
  end
end
