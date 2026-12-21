# frozen_string_literal: true

module UsageMonitoring
  # outcome is :evaluated, :partial when some alerts were left to the sweep, or :skipped when all were.
  # reason says why alerts were left: :no_alert, :events_path, :billing_pending, or why the bucket wait gave up.
  class EvaluateRealtimeContractAlertsService < BaseService
    Result = BaseResult[:outcome, :reason]

    def initialize(contract:, codes:, watermark_ms:)
      @contract = contract
      @codes = codes
      @watermark_ms = watermark_ms
      super
    end

    def call
      if alerts_moved_by_codes.empty?
        skip(:no_alert)
      else
        RealtimeUsage.consistent_reads { wait_and_evaluate }
      end

      result
    end

    private

    attr_reader :contract, :codes, :watermark_ms

    # Any metered event moves a contract-wide alert; a product alert only moves with an event of its product's metric.
    def alerts_moved_by_codes
      @alerts_moved_by_codes ||= begin
        alerts = contract.contract_alerts
        metrics = BillableMetric.where(organization_id: contract.organization_id, code: codes)
        products = Product.where(organization_id: contract.organization_id, billable_metric_id: metrics.select(:id))

        alerts.where(product_id: nil)
          .or(alerts.where(product_id: products.select(:id)))
          .order(:created_at, :id)
          .to_a
      end
    end

    def wait_and_evaluate
      wait_reason = RealtimeUsage::WaitForBucketsService.call(
        organization_id: contract.organization_id,
        pending: {contract.id => watermark_ms},
        lane: :contract_usage_alerts,
        source: :contract,
        log_context: {contract_id: contract.id}
      ).reason

      if wait_reason
        skip(wait_reason)
      else
        evaluate
      end
    end

    def evaluate
      # Read once, before the usage, which prices the windows open at that instant: never stamped across a renewal.
      measured_at = Time.current

      # A lifetime value misses a closed period until billing writes its fees: the sweep holds those alerts until then
      alerts = alerts_moved_by_codes
      held = alerts.any?(&:window_lifetime?) && contract.awaiting_billing?(measured_at)
      alerts = alerts.reject(&:window_lifetime?) if held
      return skip(:billing_pending) if alerts.empty?

      usage = Contracts::CurrentUsageService.call!(
        contract:,
        timestamp: measured_at,
        apply_taxes: false, # Never use taxes for alerting
        filters: usage_filters,
        use_usage_buckets: true,
        latency_caller: "realtime_alerts",
        report_bucket_served_segments: true
      )

      # The wait only proves that the buckets landed. Raw events land seconds later, so a usage read from them could
      # miss the event that sent the trigger.
      served_alerts, events_alerts = alerts.partition { served_from_buckets?(it, usage, measured_at) }
      return skip(:events_path) if served_alerts.empty?

      process(served_alerts, usage, measured_at)

      result.reason = (:events_path if events_alerts.any?) || (:billing_pending if held)
      result.outcome = result.reason ? :partial : :evaluated
    end

    # A contract-wide alert reads every card; product alerts only read the cards of their products.
    def usage_filters
      product_ids = alerts_moved_by_codes.map(&:product_id).uniq

      product_ids.include?(nil) ? {} : {product_ids:}
    end

    def process(alerts, usage, measured_at)
      exception_to_raise = nil

      alerts.each do |alert|
        ProcessAlertService.call!(alert:, alertable: contract, current_metrics: usage, measured_at:)
      rescue => e
        exception_to_raise ||= e
      end

      raise exception_to_raise if exception_to_raise
    end

    def served_from_buckets?(alert, usage, measured_at)
      alert.cards_in_scope(usage).flat_map(&:segments).map(&:billing_segment).all? do |segment|
        !Contracts::CurrentUsageService.metered_and_started?(segment, timestamp: measured_at) ||
          usage.bucket_served_segment_keys.include?(RealtimeUsage::FetchProductBucketsService.segment_key(segment))
      end
    end

    def skip(reason)
      result.outcome = :skipped
      result.reason = reason
    end
  end
end
