# frozen_string_literal: true

module Wallets
  # wallet_codes carries the events' targeting intent (properties.target_wallet_code): it forces
  # the refresh, it does not narrow it — the allocation cascade makes wallets interdependent.
  class RealtimeRefreshService < BaseService
    Result = BaseResult[:wallets, :reason]

    def initialize(organization_id:, customer_id:, wallet_codes: [], expected_ingested_at: {})
      @organization_id = organization_id
      @customer_id = customer_id
      @wallet_codes = wallet_codes
      @expected_ingested_at = expected_ingested_at

      super
    end

    def call
      result.wallets = []

      customer = Customer.find_by(id: customer_id, organization_id:)
      return result if customer.nil?
      return result unless customer.wallets.active.exists?

      if customer.organization.billing_paused?
        # The sweep refreshes it after the reactivation.
        customer.flag_wallets_for_refresh
        return skipped(:billing_paused)
      end

      return skipped(:not_covered) unless covered?(customer)

      # Without a watermark nothing says which buckets to expect, so a consistent read would buy nothing.
      if expected_ingested_at.empty?
        refresh(customer)
      else
        RealtimeUsage.consistent_reads { refresh(customer) }
      end
    end

    private

    attr_reader :organization_id, :customer_id, :wallet_codes, :expected_ingested_at

    # The refresh reads the usage of every active subscription with charges, and the events store can lag behind the
    # trigger: one of them served from it would write a stale balance and clear the flag the sweep selects on.
    def covered?(customer)
      customer.active_subscriptions
        .where(plan_id: Charge.where(organization_id:).select(:plan_id))
        .includes(:plan, :organization, customer: :billing_entity)
        .all? { RealtimeUsage.covers_current_window?(it) }
    end

    def refresh(customer)
      # Refreshing on buckets that have not caught up writes a stale balance and clears
      # awaiting_wallet_refresh, the flag the sweep selects on: nothing would correct it after.
      wait_reason = RealtimeUsage::WaitForBucketsService.call(
        organization_id:,
        pending: expected_ingested_at,
        lane: :wallet_refresh,
        log_context: {customer_id: customer.id}
      ).reason
      return skipped(wait_reason) if wait_reason

      if wallet_codes.present? && customer.wallets.active.where(code: wallet_codes).none?
        Rails.logger.warn(
          "[wallets] realtime refresh targeted unknown wallet codes " \
          "customer_id=#{customer.id} codes=#{wallet_codes.inspect}"
        )
      end

      started_at = Time.current
      refresh_result = Customers::RefreshWalletsService.call(customer:)
      Yabeda.realtime_usage.wallet_refresh_duration.measure({}, Time.current - started_at)
      return refresh_result unless refresh_result.success?

      result.wallets = refresh_result.wallets
      result
    end

    def skipped(reason)
      result.reason = reason
      result
    end
  end
end
