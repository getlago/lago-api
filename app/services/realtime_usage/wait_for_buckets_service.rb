# frozen_string_literal: true

module RealtimeUsage
  # Trigger and bucket upsert are two sinks of the same RisingWave epoch, unordered between
  # them: without the wait a fast consumer reads the previous epoch's usage.
  class WaitForBucketsService < BaseService
    Result = BaseResult[:reason]

    TIMEOUT = 5.seconds
    INTERVAL = 0.1
    STALE_CUTOFF = 30.seconds
    BUCKET_SOURCES = {
      subscription: [Clickhouse::UsageBucket, :subscription_id],
      contract: [Clickhouse::ProductUsageBucket, :contract_id]
    }.freeze

    # pending maps ids of the source (subscriptions or contracts) to the trigger watermark in milliseconds.
    # reason stays nil once the buckets of each one reached it, otherwise it says why the wait gave up
    # (:stale_watermark, :bucket_wait_timeout).
    # log_context names the entity the caller acts on, which its own logs key on.
    def initialize(organization_id:, pending:, lane:, source: :subscription, log_context: {})
      @organization_id = organization_id
      @bucket_model, @bucket_key = BUCKET_SOURCES.fetch(source)
      @pending = pending.dup
      @lane = lane
      @log_context = log_context
      super
    end

    def call
      return result if pending.empty?

      started_at = Time.current
      result.reason = RealtimeUsage.consistent_reads { poll }
      Yabeda.realtime_usage.bucket_wait.measure({lane:}, Time.current - started_at)
      result
    end

    private

    attr_reader :organization_id, :pending, :lane, :bucket_model, :bucket_key, :log_context

    def poll
      stale_cutoff_ms = ((Time.current - STALE_CUTOFF).to_f * 1000).to_i
      deadline = Time.current + TIMEOUT

      loop do
        pending.delete_if { |id, watermark_ms| caught_up?(id, watermark_ms) }
        return nil if pending.empty?

        # An old watermark means the consumer is behind, not ClickHouse: sleeping on it spends the
        # batch's deadline for nothing, so it gets one check and goes back to the sweep.
        stale = pending.select { |_id, ms| ms.to_i < stale_cutoff_ms }
        if stale.any?
          log_pending("usage buckets behind a stale watermark", stale)
          return :stale_watermark
        end

        if Time.current > deadline
          log_pending("usage buckets did not catch up", pending)
          return :bucket_wait_timeout
        end

        sleep INTERVAL
      end
    end

    def caught_up?(id, watermark_ms)
      # unscoped: any row version at the watermark proves the epoch landed, and FINAL would be
      # paid every cycle. uncached: the executor turns the AR query cache on, and a cached miss
      # can only time out. organization_id leads the ORDER BY, without it there is no key scan.
      bucket_model.uncached do
        bucket_model
          .unscoped
          .where(:organization_id => organization_id, bucket_key => id)
          .where("toUnixTimestamp64Milli(last_ingested_at) >= ?", watermark_ms.to_i)
          .exists?
      end
    end

    def log_pending(reason, pending)
      context = log_context.map { |key, value| " #{key}=#{value}" }.join
      Rails.logger.warn(
        "[realtime_usage] #{reason} lane=#{lane} organization_id=#{organization_id}#{context} pending=#{pending.keys.inspect}"
      )
    end
  end
end
