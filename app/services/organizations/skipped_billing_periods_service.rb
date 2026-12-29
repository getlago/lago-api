# frozen_string_literal: true

module Organizations
  # Lists the billing periods of a reactivated organization that no invoice covers, because their billing date fell
  # while it was deactivated. CS reads it to choose what to bill by hand. It only reads: nothing is billed or saved.
  # Only settled pauses are listed, since the contract operations of a pause are skipped when it is settled.
  class SkippedBillingPeriodsService < BaseService
    # period: when the usage happened. Its events only count the metrics billed in arrears: the ones billed in advance
    # were invoiced as they came. progressive_billing_invoices already charge a part of the usage of the period.
    Period = Data.define(
      :deactivated_at, :reactivated_at, :external_customer_id, :customer_name, :type, :external_id, :items, :billing_date,
      :period_started_at, :period_ended_at, :events_count, :events_before_deactivation_count, :progressive_billing_invoices
    )

    Result = BaseResult[:periods]

    def initialize(organization:)
      @organization = organization
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization

      pauses = organization.billing_pauses.where.not(settled_at: nil).order(:started_at)
      result.periods = pauses.flat_map { subscription_periods(it) + contract_periods(it) }
      result
    end

    private

    attr_reader :organization

    def subscription_periods(pause)
      subscriptions = organization.subscriptions
        .where(status: %i[active terminated], started_at: ..pause.ended_at, created_at: ..pause.ended_at)
        .where("subscriptions.terminated_at IS NULL OR subscriptions.terminated_at >= ?", pause.started_at)
        .includes(customer: :billing_entity, plan: [:fixed_charges, charges: :billable_metric])

      subscriptions.find_each.flat_map do |subscription|
        codes = subscription.plan.charges.reject(&:pay_in_advance?).map { it.billable_metric.code }.uniq
        usage_periods = skipped_periods(subscription, pause) { it.charges_from_datetime..it.charges_to_datetime }
        fixed_periods = skipped_fixed_charge_periods(subscription, pause).except(*usage_periods.keys)

        usage_periods.merge(fixed_periods).sort.map do |billing_date, range|
          usage = usage_periods.key?(billing_date)

          build_period(
            pause:, customer: subscription.customer, type: "subscription", external_id: subscription.external_id,
            items: subscription.plan.code, billing_date:, range:,
            events: usage ? subscription_events(subscription, codes) : nil,
            progressive_billing_invoices: usage ? progressive_billing_invoices(subscription, range) : []
          )
        end
      end
    end

    # A yearly or semiannual plan can bill its fixed charges monthly and its usage once per period.
    def skipped_fixed_charge_periods(subscription, pause)
      return {} if !subscription.plan.bill_fixed_charges_monthly? || subscription.plan.fixed_charges.empty?

      skipped_periods(subscription, pause) { it.fixed_charges_period_from_datetime..it.fixed_charges_period_to_datetime }
    end

    # Walks the periods from the one before the deactivation day, and keeps those whose billing date the biller skipped:
    # from the deactivation day to the reactivation day, both included, in the customer's timezone.
    def skipped_periods(subscription, pause)
      timezone = subscription.customer.applicable_timezone
      last_day = pause.ended_at.in_time_zone(timezone).to_date
      cursor = [pause.started_at.in_time_zone(timezone).beginning_of_day - 1.second, subscription.started_at].max
      periods = {}

      loop do
        range = yield(Subscriptions::DatesService.new_instance(subscription, cursor, current_usage: true))
        final = subscription.terminated? && subscription.terminated_at <= range.end
        billing_date = range.end.in_time_zone(timezone).to_date
        billing_date += 1.day unless final
        break if billing_date > last_day

        if final
          periods[billing_date] = range if range.begin < range.end && ended_without_invoice?(subscription, pause)
          break
        end

        periods[billing_date] = range unless billed_on?(subscription, billing_date, timezone)
        cursor = range.end + 1.second
      end

      periods
    end

    def ended_without_invoice?(subscription, pause)
      subscription.terminated_at.between?(pause.started_at, pause.ended_at) &&
        subscription.invoice_subscriptions.subscription_terminating.none?
    end

    # A billing day that started before the deactivation can be billed already. A subscription created with a start in
    # the past is never billed for the dates before its creation.
    def billed_on?(subscription, billing_date, timezone)
      billing_date < subscription.created_at.to_date ||
        subscription.invoice_subscriptions.exists?(recurring: true, timestamp: billing_date.in_time_zone(timezone).all_day)
    end

    def progressive_billing_invoices(subscription, range)
      subscription.invoice_subscriptions.progressive_billing.where(timestamp: range)
        .joins(:invoice).merge(Invoice.finalized)
        .order(:timestamp).pluck("invoices.number")
    end

    # `BillingOperations::SkipPausedService` completes the operations of the pause without an invoice. Operations that
    # only group paid fees leave nothing to bill.
    def contract_periods(pause)
      operations = BillingOperation.completed
        .where(organization_id: organization.id, invoice_id: nil, billing_at: pause.started_at..pause.ended_at)
        .where(processed_at: pause.ended_at..)
        .where.not(action_type: "regroup_paid_fees")
        .includes(:customer, contract_rate_card: [:contract, rate_card: {product: :billable_metric}])
        .order(:billing_at, :created_at, :id)

      operations.group_by { [it.contract_rate_card.contract, it.billing_at, it.cycle_coverage_window] }
        .map do |(contract, billing_at, range), grouped|
          codes = grouped.select { it.action_type == "close_metered_arrears" }
            .map { it.contract_rate_card.rate_card.product.billable_metric.code }.uniq

          build_period(
            pause:, customer: grouped.first.customer, type: "contract", external_id: contract.external_id,
            items: grouped.map { it.contract_rate_card.rate_card.product.code }.uniq.join(" "),
            billing_date: billing_at.in_time_zone(grouped.first.contract_rate_card.applicable_billing_timezone).to_date,
            range:, events: contract_events(contract, codes), progressive_billing_invoices: []
          )
        end
    end

    def build_period(pause:, customer:, range:, events:, progressive_billing_invoices:, **attributes)
      Period.new(
        deactivated_at: pause.started_at,
        reactivated_at: pause.ended_at,
        external_customer_id: customer.external_id,
        customer_name: customer.name,
        period_started_at: range.begin,
        period_ended_at: range.end,
        progressive_billing_invoices:,
        **attributes,
        **count_events(events, range, pause)
      )
    end

    def count_events(events, range, pause)
      events_count = events ? count_in(events, range) : 0
      before_count = if events_count.zero? || range.begin >= pause.started_at
        0
      elsif range.end <= pause.started_at
        events_count
      else
        count_in(events, range.begin...pause.started_at)
      end

      {events_count:, events_before_deactivation_count: before_count}
    end

    # ClickHouse can hold several versions of an event.
    def count_in(events, range)
      events.where(timestamp: range).distinct.count(:transaction_id)
    end

    def subscription_events(subscription, codes)
      return if codes.empty?

      model = organization.clickhouse_events_store? ? Clickhouse::EventsRaw : Event
      model.where(organization_id: organization.id, external_subscription_id: subscription.external_id, code: codes)
    end

    def contract_events(contract, codes)
      return if codes.empty?

      model = V2::EventsQuery.event_model(organization:)
      column = (model == Event) ? :external_subscription_id : :external_contract_id
      model.where(organization_id: organization.id, code: codes).where(column => contract.external_id)
    end
  end
end
