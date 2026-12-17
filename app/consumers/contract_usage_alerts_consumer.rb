# frozen_string_literal: true

# The contract counterpart of SubscriptionUsageAlertsConsumer: evaluates contract alerts seconds after their product
# buckets land. The sweep still runs on the same alerts and covers everything skipped here. The topic is keyed by
# (organization_id, customer_id), so the consumer never evaluates one contract twice at once.
class ContractUsageAlertsConsumer < ApplicationConsumer
  # A batch outliving max.poll.interval.ms gets the member evicted and the batch replayed by its
  # next owner, forever. What the deadline cuts stays with the sweep.
  CONSUME_DEADLINE = 2.minutes

  def consume
    payloads = messages.map(&:payload).compact
    return if payloads.empty?

    organization_ids = enabled_organization_ids(payloads)
    deadline = Time.current + CONSUME_DEADLINE

    contract_batches, disabled_batches = payloads
      .group_by { [it["organization_id"], it["contract_id"]] }
      .partition { |(organization_id, _), _| organization_ids.include?(organization_id) }
    report(:skipped, :not_enabled, by: disabled_batches.size) if disabled_batches.any?

    contract_batches.each_with_index do |((organization_id, contract_id), contract_payloads), index|
      if Time.current > deadline
        report(:skipped, :deadline, by: contract_batches.size - index)
        Rails.logger.warn("[alerts] contract alerts batch hit its deadline, remaining contracts left to the sweep")
        break
      end

      process(organization_id, contract_id, contract_payloads)
    end
  end

  private

  def process(organization_id, contract_id, contract_payloads)
    contract = Contract.active.find_by(id: contract_id, organization_id:) if contract_id.present?
    return report(:skipped, :contract_not_found) if contract.nil?

    # Kept as integer epoch millis end-to-end: converting through Time.at(float) can land a
    # microsecond above the stored timestamp and never match.
    watermark_ms = contract_payloads.filter_map { it["last_ingested_at"] }.max
    return report(:skipped, :no_watermark) if watermark_ms.nil?

    evaluation = UsageMonitoring::EvaluateRealtimeContractAlertsService.call!(
      contract:,
      codes: contract_payloads.filter_map { it["code"] }.uniq,
      watermark_ms:
    )
    report(evaluation.outcome, evaluation.reason || :none)
    return if evaluation.outcome == :skipped

    Yabeda.usage_monitoring.contract_usage_alerts_latency.measure({}, Time.current.to_f - (watermark_ms.to_i / 1000.0))
  rescue => e
    # Broad on purpose: an error raised out of #consume pauses the partition and replays the batch, so one
    # programming error would hold every later trigger. Sentry gets each error, and the sweep keeps the contract.
    report(:failed, :evaluation_raised)
    Rails.logger.error("[alerts] contract alerts evaluation raised contract_id=#{contract_id}: #{e.class} #{e.message}")
    Sentry.capture_exception(e, extra: {contract_id:})
  end

  def enabled_organization_ids(payloads)
    Organization
      .where(id: payloads.filter_map { it["organization_id"] }.uniq)
      .select { it.product_catalog_enabled? && RealtimeUsage.alerts_enabled?(it) }
      .map(&:id)
      .to_set
  end

  def report(outcome, reason, by: 1)
    Yabeda.usage_monitoring.contract_usage_alerts_outcomes_total.increment({outcome: outcome.to_s, reason: reason.to_s}, by:)
  end
end
