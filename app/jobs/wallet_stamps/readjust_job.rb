# frozen_string_literal: true

module WalletStamps
  # Plans, in a dry run, the moves of the stamped usage that wallets after the stamped one pay for. A
  # refresh arms it by enqueueing only; the job owns the marker and writes it once it planned.
  class ReadjustJob < ApplicationJob
    queue_as do
      customer = arguments.first
      Utils::DedicatedWorkerConfig.queue_for(
        customer&.organization_id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
      )
    end

    # The enqueue lock is released when a run starts, so a refresh that sees the overflow move can queue
    # the next one; the runtime lock drops a run that starts while another executes, so the writers
    # built on this never see two plans for one customer. The marker changes only after a plan, and the
    # running job's rearm_if_moved and the next refresh queue the dropped work again. 15 minutes is far
    # above a refresh and a walk, and bounds the wait when a worker dies holding the lock.
    unique :until_and_while_executing,
      on_conflict: :log,
      lock_ttl: 2.hours,
      runtime_lock_ttl: 15.minutes

    retry_on BaseService::LockAcquisitionFailure,
      BaseLockService::FailedToAcquireLock,
      attempts: MAX_LOCK_RETRY_ATTEMPTS,
      wait: random_lock_retry_delay

    include WalletRefreshHandling

    def self.arm(customer)
      set(wait: WalletStamps::RecomputeService.delay + 30.seconds).perform_later(customer)
    end

    def lock_key_arguments
      [arguments.first]
    end

    def perform(customer)
      return unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)
      return if customer.error_details.tax_error.exists?

      refresh = Customers::RefreshWalletsService.call!(customer:, arm: false)
      return unless refresh.overflow
      plan = WalletStamps::Readjustments::PlanService.call!(customer:, watermark: refresh.watermark, amounts: refresh.billable_metric_amounts)

      remember(customer, refresh.overflow, left_out_keys(refresh.overflow, plan.skipped))
      remember_unproven(customer, refresh.overflow, plan.skipped)
      rearm_if_moved(customer, refresh.overflow)

      plan
    rescue BaseService::ValidationFailure => e
      record_tax_error(customer, e)
    end

    private

    # The plan skips a (subscription, period, metric); the overflow keys of those groups are what it left out.
    def left_out_keys(overflow, skipped)
      groups = skipped.map { [it[:subscription_id], it[:period_start], it[:billable_metric_id]] }

      overflow.keys.select { groups.include?(it.first(3)) }
    end

    # The left out keys, at the grain of the overflow (subscription, period, metric, code), go to the skip
    # entry, which expires, so that once the reason is gone a refresh asks the guard again; the others go
    # to the marker, which a refresh trusts for 30 days.
    def remember(customer, overflow, left_out_keys)
      marker = WalletStamps::Readjustments::Marker
      return marker.clear(customer) if overflow.empty?

      left_out = overflow.slice(*left_out_keys)

      marker.write(customer, overflow: overflow.except(*left_out_keys))
      left_out.empty? ? marker.clear_skip(customer) : marker.write_skip(customer, overflow: left_out)
    end

    # A period whose billed events do not add up to what its invoice billed is skipped for that invoice until
    # another one appears, however long the skip entry lives; a period the plan walked no longer is.
    def remember_unproven(customer, overflow, skipped)
      marker = WalletStamps::Readjustments::Marker
      planned = overflow.keys.map { it.first(3) }.uniq
      mismatched = skipped.select { it[:reason] == :billed_units_mismatch }.to_h { [[it[:subscription_id], it[:period_start], it[:billable_metric_id]], it[:invoice_id]] }
      current = marker.unproven(customer)
      unproven = current.except(*planned).merge(mismatched)

      marker.write_unproven(customer, unproven) unless unproven == current
    end

    def rearm_if_moved(customer, planned)
      current = WalletStamps::Readjustments::DetectService.for_customer(customer).overflow

      self.class.arm(customer) if WalletStamps::Readjustments::Marker.meaningful_change?(previous: planned, current:)
    end
  end
end
