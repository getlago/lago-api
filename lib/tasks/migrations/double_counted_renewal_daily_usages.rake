# frozen_string_literal: true

# Repairs the daily usages of one organization that count units twice on the last day of a period,
# written before the fix of https://github.com/getlago/lago-api/pull/7845.
# For a recurring charge paid in advance, the row held the units billed when they were added during
# the period plus all the units billed on the renewal invoice.
#
# A row is repaired when the units of such a charge equal that sum. Its usage and usage_diff are computed
# again from the events and updated in place: the row keeps its id and gets a new updated_at, so the data
# exports replace it. A repaired row no longer matches, so a second run leaves it.
# Like the other days of the period, the repaired row has no taxes, and its amount only sums the fees of
# its subscription: each listed row shows its amount, taxes and total before and after.
#
# The usage is computed with the current charges of the plan. A row whose other charges would change,
# because the plan was edited since or has a minimum spend (only billed on invoices) for example, is
# skipped and listed. So is a row left as it was, and a row where no usage is found anymore for the
# charge, deleted since for example.
# A renewal billing such a charge with no daily usage on its last day, because the customer's timezone
# changed since for example, is listed as no_daily_usage.
#
# Invoices are not read again nor changed.
#
# Usage:
#   # 1. Preview (the rows are computed, then rolled back):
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
    renewals.find_each do |invoice_subscription|
      daily_usage = last_daily_usage(invoice_subscription)

      if daily_usage.nil?
        if renewal_billed?(invoice_subscription)
          counts["no_daily_usage"] += 1
          puts "subscription=#{invoice_subscription.subscription_id} usage_date=#{usage_date(invoice_subscription)} no_daily_usage"
        end
        next
      end

      charge_ids = double_counted_charge_ids(invoice_subscription, daily_usage)
      next if charge_ids.empty?

      outcome, details = repair(daily_usage, charge_ids)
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
    invoice_subscription.subscription.daily_usages.find_by(
      from_datetime: invoice_subscription.charges_from_datetime.change(usec: 0),
      to_datetime: invoice_subscription.charges_to_datetime.change(usec: 0),
      usage_date: usage_date(invoice_subscription)
    )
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

  def double_counted_charge_ids(invoice_subscription, daily_usage)
    subscription = invoice_subscription.subscription
    row_units = charges_summary(daily_usage).transform_values(&:first)

    renewed_charges.where(plan_id: subscription.plan_id).ids.select do |charge_id|
      fees = Fee.charge.where(subscription_id: subscription.id, charge_id:)
      renewed_units = fees.where(invoice_id: invoice_subscription.invoice_id, pay_in_advance_event_transaction_id: nil).sum(:units)
      added_units = fees
        .where(pay_in_advance: true)
        .where.not(pay_in_advance_event_transaction_id: nil)
        .where("(properties->>'charges_from_datetime')::timestamptz = ?", invoice_subscription.charges_from_datetime.iso8601(3))
        .where("(properties->>'charges_to_datetime')::timestamptz = ?", invoice_subscription.charges_to_datetime.iso8601(3))
        .sum(:units)

      renewed_units.positive? && added_units.positive? && row_units[charge_id] == renewed_units + added_units
    end
  end

  def repair(daily_usage, charge_ids)
    before = charges_summary(daily_usage)
    before_totals = totals(daily_usage)
    outcome = dry_run ? "to_repair" : "repaired"
    after = nil
    after_totals = nil

    DailyUsage.transaction do
      DailyUsages::FillHistoryService.call!(
        subscription: daily_usage.subscription,
        from_date: daily_usage.usage_date,
        to_date: daily_usage.usage_date,
        update_existing: true
      )
      repaired = DailyUsage.find(daily_usage.id)
      after = charges_summary(repaired)
      after_totals = totals(repaired)

      outcome = if charge_ids.any? { !after.key?(it) }
        "skipped_no_usage"
      elsif before.except(*charge_ids) != after.except(*charge_ids)
        "skipped_other_charges_changed"
      elsif before == after
        "skipped_unchanged"
      else
        outcome
      end
      raise ActiveRecord::Rollback if dry_run || outcome.start_with?("skipped")
    end

    details = charge_ids.map do |charge_id|
      units, amounts = before[charge_id].zip(after[charge_id] || [0, 0])
      "charge=#{charge_id} units=#{units.map { |u| u.to_d.to_s("F") }.join("->")} amount_cents=#{amounts.join("->")}"
    end
    details << "row " + before_totals.keys.map { "#{it}=#{before_totals[it]}->#{after_totals[it]}" }.join(" ")
    [outcome, details.join(" ")]
  rescue ActiveRecord::ActiveRecordError, BaseService::FailedResult => e
    ["error", "#{e.class}: #{e.message}"]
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
