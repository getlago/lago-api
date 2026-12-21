# frozen_string_literal: true

module UsageMonitoring
  class ProcessContractActivityService < BaseService
    Result = BaseResult

    def initialize(contract_activity:)
      @contract_activity = contract_activity
      super
    end

    def call
      return release_activity if contract_activity.organization.billing_paused?

      # A terminated or canceled contract is no longer evaluated; its alerts stay readable
      return delete_activity unless contract.active?

      alerts = contract.contract_alerts.load
      return delete_activity if alerts.empty?

      # Read once, before the usage, which prices the windows open at that instant: never stamped across a renewal.
      # Bucket-served segments may trail it by the pipeline lag; the contract's next activity catches up.
      measured_at = Time.current

      # A period that just closed leaves the usage before billing writes its fees, so a lifetime value would dip:
      # lifetime alerts wait for the billing run, and the activity goes back to the clock until then.
      @held = alerts.any?(&:window_lifetime?) && contract.awaiting_billing?(measured_at)
      alerts = alerts.reject(&:window_lifetime?) if held
      return finish_activity if alerts.empty?

      begin
        usage = Contracts::CurrentUsageService.call!(
          contract:,
          timestamp: measured_at,
          apply_taxes: false, # Never use taxes for alerting
          use_usage_buckets: true,
          latency_caller: "alerts"
        )
      rescue
        # As for subscriptions, a usage that failed to build is not retried: the next activity, or the next tick for a
        # held one, evaluates the contract again
        finish_activity
        raise
      end

      exception_to_raise = nil

      alerts.each do |alert|
        ProcessAlertService.call!(alert:, alertable: contract, current_metrics: usage, measured_at:)
      rescue => e
        exception_to_raise ||= e
      end

      finish_activity
      raise exception_to_raise if exception_to_raise

      result
    end

    private

    attr_reader :contract_activity, :held

    delegate :contract, to: :contract_activity

    # Enqueued before the deactivation: handed back to the sweep, which picks it up after the reactivation.
    def release_activity
      contract_activity.update_columns(enqueued: false, enqueued_at: nil) # rubocop:disable Rails/SkipsModelValidations
      result
    end

    def delete_activity
      contract_activity.delete
      result
    end

    # The clock enqueues a held activity again on its next tick
    def finish_activity
      if held
        contract_activity.update!(enqueued: false, enqueued_at: nil)
        result
      else
        delete_activity
      end
    end
  end
end
