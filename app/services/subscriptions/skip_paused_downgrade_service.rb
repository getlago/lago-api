# frozen_string_literal: true

module Subscriptions
  # Applies a pending downgrade that fell due while its organization was deactivated, on its due date and with no
  # invoice. The biller skips that date, so the customer would keep the previous plan until the next one.
  class SkipPausedDowngradeService < BaseService
    Result = BaseResult[:subscription]

    def initialize(subscription:, paused_from:, paused_until:)
      @subscription = subscription
      @paused_from = paused_from
      @paused_until = paused_until
      super
    end

    def call
      return result.not_found_failure!(resource: "subscription") unless subscription

      result.subscription = subscription
      return result unless subscription.active? && next_subscription&.pending?

      # A payment rule needs the first invoice to be paid: the downgrade waits for the next billing date.
      if due_during_pause? && !ends_by_due_date? && next_subscription.activation_rules.none?(&:applicable?)
        ActivateService.call!(subscription: next_subscription, timestamp: due_at, without_invoice: true)
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :subscription, :paused_from, :paused_until

    def next_subscription
      @next_subscription ||= subscription.next_subscription
    end

    # The first billing day after the downgrade was requested. The biller also switches the plans on a monthly billing
    # day of the charges of a longer plan.
    def due_at
      @due_at ||= begin
        dates = DatesService.new_instance(subscription, next_subscription.created_at, current_usage: true)
        period_end = [dates.next_end_of_period, dates.charges_to_datetime, dates.fixed_charges_to_datetime].compact.min
        period_end.in_time_zone(timezone).tomorrow.beginning_of_day
      end
    end

    # Also when the pause started on the due day, before the biller ran, unless it ended the same day: the biller still
    # takes it then.
    def due_during_pause?
      return due_at <= paused_until if due_at >= paused_from

      due_at.to_date == paused_from.in_time_zone(timezone).to_date && paused_until > due_at.end_of_day
    end

    # The subscription ends first, which cancels its downgrade.
    def ends_by_due_date?
      subscription.ending_at.present? && subscription.ending_at <= due_at.end_of_day
    end

    def timezone
      subscription.customer.applicable_timezone
    end
  end
end
