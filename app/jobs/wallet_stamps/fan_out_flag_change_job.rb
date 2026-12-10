# frozen_string_literal: true

module WalletStamps
  class FanOutFlagChangeJob < ApplicationJob
    BATCH_SIZE = 1000

    queue_as :low_priority

    def perform(organization, enabled, flipped_at = nil)
      if enabled
        return unless organization.feature_flag_enabled?(:top_prio_wallet_stamping)

        enqueue_all(customer_ids_with_stampable_wallet(organization)) { WalletStamps::RecomputeJob.new(it, true, flipped_at) }
      else
        ids = customer_ids_with_stampable_wallet(organization) | customer_ids_with_stamps(organization)

        stopped_at = flipped_at || Time.current

        enqueue_all(ids) { WalletStamps::StopJob.new(it, stopped_at) }
      end
    end

    private

    def enqueue_all(customer_ids, &)
      customer_ids.each_slice(BATCH_SIZE) do |ids|
        customers = Customer.where(id: ids).select(:id, :organization_id)

        ApplicationJob.perform_all_later(customers.map(&))
      end
    end

    def customer_ids_with_stampable_wallet(organization)
      Customer
        .where(organization_id: organization.id)
        .where(id: Subscription.active.where(organization_id: organization.id).select(:customer_id))
        .where(id: Wallet.active.where(organization_id: organization.id).where.not(code: [nil, ""]).select(:customer_id))
        .ids
    end

    def customer_ids_with_stamps(organization)
      WalletStamp.where(organization_id: organization.id).distinct.pluck(:customer_id)
    end
  end
end
