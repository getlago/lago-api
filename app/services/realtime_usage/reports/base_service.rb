# frozen_string_literal: true

module RealtimeUsage
  module Reports
    # The organization-wide reads behind the real-time usage pages. They answer from the usage
    # buckets alone, so they only see the events the stream matched to a served charge, or to a
    # product on the product pipeline.
    class BaseService < ::BaseService
      include BucketReads

      def initialize(
        organization:,
        from_datetime: nil,
        to_datetime: nil,
        external_customer_id: nil,
        external_subscription_id: nil,
        external_contract_id: nil
      )
        @organization = organization
        @external_subscription_id = external_subscription_id
        @external_contract_id = external_contract_id
        @window = Window.new(from_datetime:, to_datetime:, timezone: organization.timezone)
        @bucket_source = if organization.product_events_pipeline?
          ProductSource.new(organization:, window:, external_customer_id:, external_contract_id:)
        else
          SubscriptionSource.new(organization:, window:, external_customer_id:, external_subscription_id:)
        end

        super
      end

      # The bucket pipeline leaves recurring metrics out, so they have no usage to report.
      def self.served?(billable_metric)
        SUPPORTED_AGGREGATION_TYPES.include?(billable_metric.aggregation_type) && !billable_metric.recurring?
      end

      private

      attr_reader :organization, :external_subscription_id, :external_contract_id, :window, :bucket_source

      def validate_request
        return result.forbidden_failure! unless RealtimeUsage.enabled?(organization)

        errors = window.errors.merge(pipeline_errors)
        result.validation_failure!(errors:) if errors.present?
      end

      # An organization's usage is on one pipeline, so a filter on the other's entity would only
      # answer an empty page.
      def pipeline_errors
        field = if bucket_source.is_a?(ProductSource)
          :external_subscription_id if external_subscription_id.present?
        elsif external_contract_id.present?
          :external_contract_id
        end

        field ? {field => ["not_on_pipeline"]} : {}
      end

      def validate_billable_metric(billable_metric)
        return if self.class.served?(billable_metric)

        result.single_validation_failure!(field: :billable_metric_code, error_code: "unsupported_aggregation_type")
      end

      # The folded series is cut from the dimensions of the whole window, so it names no usage a
      # filter could select.
      def validate_dimension_keys(dimension_keys)
        return unless dimension_keys&.include?(BillableMetricsService::OTHER_KEY)

        result.single_validation_failure!(field: :dimension_keys, error_code: "invalid_dimension_key")
      end

      def base_scope
        bucket_source.scope
      end

      def dimension_key_for(codes)
        bucket_source.dimension_key(codes)
      end

      def connection
        bucket_source.model.connection
      end

      # The dimensions of each metric, biggest first, ranked and cut in ClickHouse so a page never
      # loads the tail. Every row also carries the units and the number of dimensions of its
      # metric, which the folded series and the pagination are built from.
      #
      # Returns [code, dimension, units, metric_units, dimensions_count] rows.
      def ranked_dimensions(billable_metrics:, dimension_key:, limit:, dimension_keys: nil, offset: 0)
        sql = usage_sql(billable_metrics:, dimension_key:, dimension_keys:)

        rows = with_retry do
          connection.select_rows(<<~SQL.squish)
            SELECT code, series, units, sum(units) OVER (PARTITION BY code), count() OVER (PARTITION BY code)
            FROM (#{sql})
            ORDER BY code, units DESC, series
            LIMIT #{offset.to_i}, #{limit.to_i} BY code
          SQL
        end

        rows.map do |code, dimension, units, metric_units, dimensions_count|
          [code, dimension, BigDecimal(units.to_s), BigDecimal(metric_units.to_s), dimensions_count.to_i]
        end
      end

      def dimensions_count(billable_metric:, dimension_key:, dimension_keys: nil)
        sql = usage_sql(billable_metrics: [billable_metric], dimension_key:, dimension_keys:)

        with_retry { connection.select_value("SELECT count() FROM (#{sql})").to_i }
      end

      # Returns [code, period, series, units] rows.
      def period_rows(billable_metrics:, dimension_key:, dimension_keys: nil, keys: nil, series_sql: "dimension")
        sql = usage_sql(billable_metrics:, dimension_key:, dimension_keys:, keys:, by_period: true, series_sql:)

        with_retry { connection.select_rows(sql) }.map do |code, period, series, units|
          [code, period.to_i, series, BigDecimal(units.to_s)]
        end
      end

      # Billing reads every entity on its own, so each one aggregates as its metric does before
      # the entities add up; the series fold last, so a folded max is still a sum of real maxes.
      #
      # Returns the SQL of [code, (period,) series, units] rows.
      def usage_sql(billable_metrics:, dimension_key:, dimension_keys: nil, keys: nil, by_period: false, series_sql: "dimension")
        codes = billable_metrics.map(&:code)
        metric_scope = base_scope.where(code: codes)

        scope = metric_scope.where(bucket_source.read_items_condition(metric_scope))
        scope = scope.where("#{dimension_key.sql} IN (#{quote_list(dimension_keys)})") if dimension_keys
        scope = scope.where("#{dimension_key.sql} IN (#{quote_list(keys)})") if keys

        period = by_period ? "period, " : ""

        per_entity = scope
          .group(Arel.sql("code, #{bucket_source.entity_column}, #{period}dimension"))
          .select(Arel.sql(<<~SQL.squish))
            code, #{bucket_source.entity_column}, #{"#{period_sql} AS period, " if by_period}
            #{dimension_key.sql} AS dimension, #{units_sql(billable_metrics)} AS value
          SQL
          .to_sql

        <<~SQL.squish
          SELECT code, #{period}#{series_sql} AS series, sum(value) AS units
          FROM (#{per_entity})
          GROUP BY code, #{period}series
        SQL
      end

      # A bucket holds the max or the latest value of its 15 minutes, so a period or a window
      # takes the max of the maxes and the value of its latest bucket.
      def units_sql(billable_metrics)
        codes = billable_metrics.group_by(&:aggregation_type).transform_values { |metrics| metrics.map(&:code) }

        sql = "sum(units)"
        sql = "if(code IN (#{quote_list(codes["latest_agg"])}), argMax(units, last_event_at), #{sql})" if codes["latest_agg"]
        sql = "if(code IN (#{quote_list(codes["max_agg"])}), max(units), #{sql})" if codes["max_agg"]
        sql
      end

      def period_sql
        window.period_sql(quote(window.timezone))
      end

      def rescue_read_errors
        yield
      rescue *READ_ERRORS => e
        Sentry.capture_exception(e)
        result.service_failure!(code: "usage_buckets_read_failure", message: e.message, error: e)
      end
    end
  end
end
