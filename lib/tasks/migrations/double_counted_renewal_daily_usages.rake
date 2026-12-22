# frozen_string_literal: true

require "timecop"

# Repairs the daily usages of one organization that count units twice on the last day of a period,
# written before the fix of https://github.com/getlago/lago-api/pull/7845.
# For a recurring charge paid in advance, the row held the units billed when they were added during
# the period plus all the units billed on the renewal invoice.
#
# The fees of the renewal invoice are not compared with the row: a draft is computed again until it is
# finalized, so they can differ from the ones the row was built from. For each charge with units added
# during the period, the usage is computed again from the events, and the row is repaired when it holds
# more units. A repaired row holds the computed units, so a second run leaves it.
#
# Only the usage of these charges is replaced, and the usage_diff is computed again. The other charges and
# the dates of the row do not change. The row keeps its id and gets a new updated_at, so the data exports
# replace it. Like the other days of the period, the repaired row has no taxes, and its amount only sums the
# charges of its subscription: each listed row shows its amount, taxes and total before and after.
#
# The usage is computed with the current charges of the plan. A row where no usage is found anymore for the
# charge, deleted since for example, is skipped and listed.
# When the timezone of the customer changed since, the usage is computed in the previous one. The row is
# skipped and listed when the computed period does not have exactly its dates.
# A renewal billing such a charge with no daily usage on its last day is listed as no_daily_usage.
#
# Invoices are not changed.
#
# Usage:
#   # 1. Preview (the rows are computed, and nothing is written):
#   lago exec api bundle exec rails migrations:double_counted_renewal_daily_usages \
#     ORGANIZATION_ID=<uuid> FROM_DATE=2026-08-01
#
#   # 2. Apply, on one subscription first:
#   lago exec api bundle exec rails migrations:double_counted_renewal_daily_usages \
#     ORGANIZATION_ID=<uuid> FROM_DATE=2026-08-01 SUBSCRIPTION_IDS=<uuid> DRY_RUN=false
#
# Env:
#   ORGANIZATION_ID   Required. Organization whose daily usages are repaired.
#   FROM_DATE         Required ISO 8601 date. Only periods ending on or after FROM_DATE (UTC).
#   SUBSCRIPTION_IDS  Comma-separated subscription ids. Default: all the subscriptions.
#   DRY_RUN           "false" to apply the repair. Default: true (report only).

class DoubleCountedRenewalDailyUsages
  def initialize(organization_id:, from_date:, subscription_ids:, dry_run:)
    @organization_id = organization_id
    @from_date = from_date
    @subscription_ids = subscription_ids
    @dry_run = dry_run
  end

  def call
    puts "Double-counted renewal daily usages [#{dry_run ? "DRY RUN" : "LIVE"}]"

    counts = Hash.new(0)
    seen_ids = Set.new
    renewals.find_each do |invoice_subscription|
      daily_usage = last_daily_usage(invoice_subscription)

      if daily_usage.nil?
        if renewal_billed?(invoice_subscription)
          counts["no_daily_usage"] += 1
          puts "subscription=#{invoice_subscription.subscription_id} usage_date=#{usage_date(invoice_subscription)} no_daily_usage"
        end
        next
      end

      # A renewal invoice voided and generated again has the same last day
      next unless seen_ids.add?(daily_usage.id)

      charge_ids = added_charge_ids(invoice_subscription, daily_usage)
      next if charge_ids.empty?

      outcome, details = repair(daily_usage, charge_ids)
      next if outcome.nil?

      counts[outcome] += 1
      puts "#{daily_usage.id} subscription=#{daily_usage.subscription_id} usage_date=#{daily_usage.usage_date} #{outcome} #{details}"
    end

    puts "Summary: #{counts.empty? ? "nothing to repair" : counts.map { |outcome, count| "#{outcome}=#{count}" }.join(", ")}"
    abort "Some daily usages could not be repaired" if counts["error"].positive?
  end

  private

  attr_reader :organization_id, :from_date, :subscription_ids, :dry_run

  def renewals
    scope = InvoiceSubscription
      .where(organization_id:, invoicing_reason: :subscription_periodic)
      .where("charges_to_datetime >= ?", from_date)
      .where(subscription_id: Subscription.where(organization_id:, plan_id: renewed_charges.select(:plan_id)).select(:id))
      .includes(subscription: {customer: [:organization, :billing_entity]})
    scope = scope.where(subscription_id: subscription_ids) if subscription_ids.any?
    scope
  end

  def renewed_charges
    Charge.with_discarded.where(organization_id:).pay_in_advance.joins(:billable_metric).where(billable_metrics: {recurring: true})
  end

  def last_daily_usage(invoice_subscription)
    daily_usages = invoice_subscription.subscription.daily_usages.where(
      from_datetime: invoice_subscription.charges_from_datetime.change(usec: 0),
      to_datetime: invoice_subscription.charges_to_datetime.change(usec: 0)
    )
    return daily_usages.find_by(usage_date: usage_date(invoice_subscription)) unless timezone_changed?(invoice_subscription)

    # The row is dated in the previous timezone of the customer
    daily_usages.order(usage_date: :desc).first
  end

  # A period ends at the end of a day in the timezone the customer had when it was billed
  def timezone_changed?(invoice_subscription)
    period_end = invoice_subscription.charges_to_datetime.in_time_zone(invoice_subscription.subscription.customer.applicable_timezone)
    period_end.to_i != period_end.end_of_day.to_i
  end

  def usage_date(invoice_subscription)
    timezone = invoice_subscription.subscription.customer.applicable_timezone
    invoice_subscription.charges_to_datetime.in_time_zone(timezone).to_date
  end

  def renewal_billed?(invoice_subscription)
    Fee.charge
      .where(invoice_id: invoice_subscription.invoice_id, subscription_id: invoice_subscription.subscription_id)
      .where(charge_id: renewed_charges.select(:id))
      .where("units > 0")
      .exists?
  end

  # Charges of the row with units billed when they were added during the period
  def added_charge_ids(invoice_subscription, daily_usage)
    subscription = invoice_subscription.subscription

    Fee.charge
      .where(subscription_id: subscription.id, charge_id: renewed_charges.where(plan_id: subscription.plan_id).select(:id))
      .where(pay_in_advance: true)
      .where.not(pay_in_advance_event_transaction_id: nil)
      .where("(properties->>'charges_from_datetime')::timestamptz = ?", invoice_subscription.charges_from_datetime.iso8601(3))
      .where("(properties->>'charges_to_datetime')::timestamptz = ?", invoice_subscription.charges_to_datetime.iso8601(3))
      .group(:charge_id)
      .having("SUM(units) > 0")
      .pluck(:charge_id) & charges_summary(daily_usage).keys
  end

  def repair(daily_usage, charge_ids)
    before = charges_summary(daily_usage)
    before_totals = totals(daily_usage)

    usage = computed_usage(daily_usage, charge_ids)
    return ["skipped_period_changed", nil] if usage && !same_period?(daily_usage, usage)

    computed_charges = usage.to_h.fetch("charges_usage", []).index_by { it["charge"]["lago_id"] }
    return ["skipped_no_usage", "charge=#{(charge_ids - computed_charges.keys).join(",")}"] if charge_ids.any? { !computed_charges.key?(it) }

    double_counted = computed_charges.select { |charge_id, charge_usage| before[charge_id].first > BigDecimal(charge_usage["units"]) }
    return if double_counted.empty?

    replace_charges(daily_usage, double_counted)
    unless dry_run
      daily_usage.usage_diff = DailyUsages::ComputeDiffService.call!(daily_usage:).usage_diff
      daily_usage.save!
    end

    after = charges_summary(daily_usage)
    after_totals = totals(daily_usage)
    details = double_counted.keys.map do |charge_id|
      units, amounts = before[charge_id].zip(after[charge_id])
      "charge=#{charge_id} units=#{units.map { |u| u.to_d.to_s("F") }.join("->")} amount_cents=#{amounts.join("->")}"
    end
    details << "row " + before_totals.keys.map { "#{it}=#{before_totals[it]}->#{after_totals[it]}" }.join(" ")
    [dry_run ? "to_repair" : "repaired", details.join(" ")]
  rescue ActiveRecord::ActiveRecordError, BaseService::FailedResult => e
    ["error", "#{e.class}: #{e.message}"]
  end

  # Same computation as DailyUsages::FillHistoryService, for the given charges only
  def computed_usage(daily_usage, charge_ids)
    # A separate copy: the timezone set below must not reach the customer loaded by renewals
    subscription = Subscription.find(daily_usage.subscription_id)
    charge_ids = subscription.plan.charges.where(id: charge_ids).ids
    return if charge_ids.empty?

    # Not saved: the usage is computed on the dates of the row, in the timezone the customer had
    end_of_day = daily_usage.usage_date.in_time_zone(subscription.customer.applicable_timezone).end_of_day
    if end_of_day.to_i != daily_usage.to_datetime.to_i
      subscription.customer.timezone = previous_timezone(daily_usage)
      end_of_day = daily_usage.usage_date.in_time_zone(subscription.customer.applicable_timezone).end_of_day
    end

    Timecop.thread_safe = true
    usage = Timecop.freeze(end_of_day) do
      Invoices::CustomerUsageService.call!(
        customer: subscription.customer,
        subscription:,
        apply_taxes: false,
        with_cache: false,
        max_timestamp: end_of_day,
        with_zero_units_filters: false,
        usage_filters: UsageFilters.new(filter_by_charge_id: charge_ids)
      ).usage
    end
    usage.fees = usage.fees.select(&:non_zero?)
    ::V1::Customers::UsageSerializer.new(usage, includes: %i[charges_usage]).serialize.as_json
  end

  # Fixed offset of the timezone in which the period ended at the end of the usage date.
  # The sign of these names is inverted: Etc/GMT-9 is 9 hours ahead of UTC. An offset without a
  # name, such as half an hour, falls back to UTC: the dates then differ, and the row is skipped.
  def previous_timezone(daily_usage)
    offset = (daily_usage.usage_date.in_time_zone("UTC").end_of_day.to_i - daily_usage.to_datetime.to_i) / 3600.0
    name = format("Etc/GMT%+d", -offset)
    (offset % 1 == 0 && ActiveSupport::TimeZone[name]) ? name : "UTC"
  end

  def same_period?(daily_usage, usage)
    %w[from_datetime to_datetime].all? { Time.zone.parse(usage[it]).to_i == daily_usage[it].to_i }
  end

  def replace_charges(daily_usage, charges)
    usage = daily_usage.usage.deep_dup
    usage["charges_usage"].map! { charges.fetch(it["charge"]["lago_id"], it) }
    usage["amount_cents"] = usage["charges_usage"].sum { it["amount_cents"] }
    usage["taxes_amount_cents"] = 0
    usage["total_amount_cents"] = usage["amount_cents"]
    daily_usage.usage = usage
  end

  def totals(daily_usage)
    daily_usage.usage.slice("amount_cents", "taxes_amount_cents", "total_amount_cents")
  end

  # Units and amount of each charge
  def charges_summary(daily_usage)
    daily_usage.usage["charges_usage"].to_h { [it["charge"]["lago_id"], [BigDecimal(it["units"]), it["amount_cents"]]] }
  end
end

namespace :migrations do
  desc "Repair the daily usages counting units twice on the last day of a period (DRY_RUN=true by default)"
  task double_counted_renewal_daily_usages: :environment do
    usage = "Usage: rake migrations:double_counted_renewal_daily_usages ORGANIZATION_ID=<uuid> FROM_DATE=<date> " \
      "[SUBSCRIPTION_IDS=<uuid>,<uuid>] [DRY_RUN=false]"
    organization_id = ENV["ORGANIZATION_ID"].presence
    abort "Missing ORGANIZATION_ID\n\n#{usage}" if organization_id.blank?
    abort "Missing FROM_DATE\n\n#{usage}" if ENV["FROM_DATE"].blank?

    from_date = begin
      Date.iso8601(ENV["FROM_DATE"])
    rescue Date::Error
      abort "Invalid FROM_DATE: #{ENV["FROM_DATE"]} (expected an ISO 8601 date, such as 2026-08-01)"
    end

    DoubleCountedRenewalDailyUsages.new(
      organization_id:,
      from_date:,
      subscription_ids: ENV["SUBSCRIPTION_IDS"].to_s.split(",").map(&:strip).compact_blank,
      dry_run: ENV.fetch("DRY_RUN", "true") != "false"
    ).call
  end
end
