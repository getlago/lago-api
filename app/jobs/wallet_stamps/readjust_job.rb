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

    # Released when the job starts, so a refresh that sees the overflow move during a run can queue the next one.
    unique :until_executing, on_conflict: :log, lock_ttl: 2.hours

    retry_on BaseService::LockAcquisitionFailure,
      BaseLockService::FailedToAcquireLock,
      attempts: MAX_LOCK_RETRY_ATTEMPTS,
      wait: random_lock_retry_delay

    retry_on ActiveRecord::StaleObjectError, wait: :polynomially_longer, attempts: 6

    retry_on(
      BaseService::TooManyProviderRequestsFailure,
      wait: linear_delay(5, max_seconds: 30),
      attempts: 10
    ) do |job, error|
      Rails.logger.warn(
        "ReadjustJob reached max throttling retry attempts " \
        "customer_id=#{job.arguments.first&.id} provider=#{error.provider_name}"
      )
    end

    retry_on(*Integrations::Aggregator::BaseService.retryable_errors, wait: :polynomially_longer, attempts: 6)

    def self.arm(customer)
      set(wait: WalletStamps::RecomputeService.delay + 30.seconds).perform_later(customer)
    end

    def perform(customer)
      return unless customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)
      return if customer.error_details.tax_error.exists?

      refresh = Customers::RefreshWalletsService.call!(customer:, arm: false)
      plan = WalletStamps::Readjustments::PlanService.call!(customer:, watermark: refresh.watermark, amounts: refresh.billable_metric_amounts)

      remember(customer, refresh)
      rearm_if_moved(customer, refresh.overflow)

      plan
    rescue BaseService::ValidationFailure => e
      tax_error = Array(e.messages[:tax_error])

      raise unless tax_error.any? { |msg| msg.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID) }

      ErrorDetails::CreateService.call!(
        owner: customer,
        organization: customer.organization,
        params: {
          error_code: :tax_error,
          details: {
            tax_error: e.messages[:tax_error]&.first,
            backtrace: e.backtrace,
            error: e.inspect.to_json
          }.compact
        }
      )
    end

    private

    def remember(customer, refresh)
      marker = WalletStamps::Readjustments::Marker

      if refresh.overflow.empty?
        marker.clear(customer)
      else
        marker.write(customer, overflow: refresh.overflow, watermark: refresh.watermark)
      end
    end

    def rearm_if_moved(customer, planned)
      current = WalletStamps::Readjustments::DetectService.for_customer(customer).overflow

      self.class.arm(customer) if WalletStamps::Readjustments::Marker.meaningful_change?(previous: planned, current:)
    end
  end
end
