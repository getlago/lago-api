# frozen_string_literal: true

module WalletStamps
  class FanOutFlagChangeJob < ApplicationJob
    queue_as do
      organization = arguments.first
      Utils::DedicatedWorkerConfig.queue_for(
        organization&.id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
      )
    end

    def perform(organization, enabled)
      return unless organization.feature_flag_enabled?(:top_prio_wallet_stamping) == enabled

      job_class = enabled ? WalletStamps::RecomputeJob : WalletStamps::StopJob
      customers = enabled ? customers_with_active_subscription(organization) : customers_with_stamps(organization)

      customers.find_in_batches(batch_size: 1000) do |batch|
        ApplicationJob.perform_all_later(batch.map { job_class.new(it) })
      end
    end

    private

    def customers_with_active_subscription(organization)
      organization.customers.where(id: Subscription.active.where(organization_id: organization.id).select(:customer_id))
    end

    def customers_with_stamps(organization)
      organization.customers.where(id: WalletStamp.where(organization_id: organization.id).select(:customer_id))
    end
  end
end
