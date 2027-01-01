# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::ProcessContractActivityService, :premium do
  subject(:result) { described_class.call(contract_activity:) }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog]) }
  let_it_be(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let_it_be(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
  let_it_be(:product) { create(:product, :metered, organization:, billable_metric:) }
  let_it_be(:rate_card) { create(:rate_card, organization:, product:, currency: "EUR") }
  # The service loads the contract's alerts on it, which a shared instance would carry over to the next example
  let_it_be(:contract, refind: true) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }

  let(:now) { Time.zone.parse("2027-02-10 12:00:00") }
  let(:billing_scope) { :cycle }
  # Billed in arrears, so its clock is due at the end of February
  let(:next_billing_at) { Time.zone.parse("2027-03-01") }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, next_billing_at:,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end
  let(:contract_activity) { create(:contract_activity, organization:, contract:, enqueued: true, enqueued_at: now) }
  let(:alert) do
    create(:contract_usage_units_alert, organization:, contract_external_id: contract.external_id, product:, thresholds: [1, 2])
  end

  # One monthly card at 2 EUR per event, from Jan 1, and one event in January and two in February
  before_all do
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"),
      rate_properties: {"amount" => "2"})

    %w[2027-01-10 2027-02-03 2027-02-05].each do |day|
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse(day))
    end
  end

  before do
    travel_to(now)
    contract_rate_card
    alert
    allow(Contracts::CurrentUsageService).to receive(:call!).and_call_original
  end

  context "when the organization was deactivated after the activity was enqueued" do
    include_context "with self-serve enabled"

    before { organization.update!(activation_status: :deactivated, deactivation_reason: "payment_overdue", deactivated_at: Time.current) }

    it "computes nothing and leaves the activity to the sweep" do
      expect(result).to be_success

      expect(Contracts::CurrentUsageService).not_to have_received(:call!)
      expect(contract_activity.reload).to have_attributes(enqueued: false, enqueued_at: nil)
    end
  end

  # The start of a window, as the alert stores it in the customer's timezone
  def window(started_at, value)
    {"started_at" => Time.zone.parse(started_at).strftime("%Y-%m-%dT%H:%M:%S.%6N"), "value" => BigDecimal(value).to_s("F")}
  end

  def contract_activity_kept?
    UsageMonitoring::ContractActivity.exists?(contract_activity.id)
  end

  # A closed period of the card, billed at 2 EUR per event
  def bill(from, to, units, invoice: create(:invoice, :draft, organization:, customer:))
    from = Time.zone.parse(from)
    to = Time.zone.parse(to)
    create(
      :product_fee,
      organization:, invoice:, subscription: nil, rate_card_rate: RateCardRate.find_by!(rate_card_id: rate_card.id),
      contract:, contract_rate_card:, units:, events_count: units, amount_cents: units * 200,
      properties: {
        "charges_from_datetime" => from.utc.iso8601(6),
        "charges_to_datetime" => BillingSegment.inclusive_end(to).utc.iso8601(6),
        "charges_duration" => Billing::Days.between(from, to, timezone: "UTC")
      }
    )
  end

  def record_alarm(threshold)
    threshold.update!(notify_on: %w[triggered resolved])
    create(:contract_triggered_alert, alert:, organization:, contract:,
      crossed_thresholds: [{code: threshold.code, value: threshold.value.to_s, recurring: false}])
  end

  it "triggers every threshold the usage is already past, from 0, at the first evaluation (B1)" do
    expect(result).to be_success

    triggered = alert.all_triggered_alerts.sole
    expect(triggered).to have_attributes(
      kind: "triggered",
      contract:,
      previous_value: 0,
      current_value: 2, # the Feb 3 and Feb 5 events: the Jan 10 one is in the closed window
      triggered_at: now
    )
    expect(triggered.crossed_thresholds).to eq([
      {"code" => "warn1", "value" => "1.0", "recurring" => false},
      {"code" => "warn2", "value" => "2.0", "recurring" => false}
    ])
    expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", triggered)
    expect(alert.reload).to have_attributes(
      previous_value: 2,
      previous_windows: {product.id => window("2027-02-01", 2)},
      last_processed_at: now
    )
  end

  it "deletes the contract activity" do
    expect(result).to be_success
    expect(contract_activity_kept?).to be(false)
  end

  context "with several alerts on the contract" do
    let(:amount_alert) do
      create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, thresholds: [300])
    end

    before { amount_alert }

    it "evaluates them all on one usage read, before taxes" do
      expect(result).to be_success

      expect(Contracts::CurrentUsageService).to have_received(:call!).once
      expect(Contracts::CurrentUsageService).to have_received(:call!).with(contract:, timestamp: now, apply_taxes: false, use_usage_buckets: true, latency_caller: "alerts")
      expect(alert.reload).to have_attributes(previous_value: 2, last_processed_at: now)
      expect(amount_alert.reload).to have_attributes(previous_value: 400, last_processed_at: now) # 2 February events at 2 EUR
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", alert.all_triggered_alerts.sole)
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", amount_alert.all_triggered_alerts.sole)
    end
  end

  context "when the usage read ends after a renewal it started before" do
    let(:now) { Time.zone.parse("2027-01-31 23:59:59") }

    before do
      allow(Contracts::CurrentUsageService).to receive(:call!).and_wrap_original do |method, **args|
        travel(2.seconds)
        method.call(**args)
      end
    end

    it "prices the window open when the read started, and stamps the alert with that instant" do
      expect(result).to be_success

      expect(Contracts::CurrentUsageService).to have_received(:call!).with(contract:, timestamp: now, apply_taxes: false, use_usage_buckets: true, latency_caller: "alerts")
      expect(alert.all_triggered_alerts.sole).to have_attributes(
        current_value: 1, # the Jan 10 event, in the January window
        triggered_at: now + 2.seconds
      )
      expect(alert.reload).to have_attributes(
        previous_value: 1,
        previous_windows: {product.id => window("2027-01-01", 1)},
        last_processed_at: now
      )
    end
  end

  context "with the product usage buckets", clickhouse: {clean_before: true} do
    include_context "with realtime usage availability"

    let(:feature_flags) { %w[product_catalog realtime_usage] }

    before do
      ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
      organization.update!(clickhouse_events_store: true, feature_flags:)
      organization.update!(realtime_usage_ingestion_started_at: Time.utc(2000), realtime_usage_serving_starts_at: Time.utc(2000))
      # Set up before the segment opened on Feb 1, so nothing sends it back to the events.
      contract.applied_rate_cards.update_all(created_at: Time.zone.parse("2027-01-15")) # rubocop:disable Rails/SkipsModelValidations
      # The bucket disagrees with the 2 February events: the value tells which one the alert read.
      %w[2027-02-03 2027-02-05].each do |day|
        create(:clickhouse_product_events_enriched, organization:, external_contract_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.zone.parse(day), properties: {}, value: "1")
      end
      create(:clickhouse_product_usage_bucket, contract:, product:, aggregation_type: "count",
        bucket: Time.zone.parse("2027-02-05"), last_event_at: Time.zone.parse("2027-02-05"), units: "5.0", events_count: 5)
      allow(Yabeda.realtime_usage.contract_usage_duration).to receive(:measure)
    end

    after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

    it "evaluates the alert on the usage served from the buckets" do
      expect(result).to be_success

      expect(alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 5)
      expect(alert.reload).to have_attributes(previous_value: 5, previous_windows: {product.id => window("2027-02-01", 5)})
      expect(Yabeda.realtime_usage.contract_usage_duration).to have_received(:measure).with({caller: "alerts", path: "buckets"}, anything)
    end

    context "without the realtime usage flag" do
      let(:feature_flags) { %w[product_catalog] }

      it "evaluates the alert on the events" do
        expect(result).to be_success

        expect(alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 2)
        expect(Yabeda.realtime_usage.contract_usage_duration).to have_received(:measure).with({caller: "alerts", path: "events"}, anything)
      end
    end

    context "when the buckets cannot be read" do
      before do
        allow(Clickhouse::ProductUsageBucket).to receive(:where).and_raise(ActiveRecord::ConnectionNotEstablished)
        allow(Sentry).to receive(:capture_exception)
      end

      it "evaluates the alert on the events" do
        expect(result).to be_success

        expect(alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 2)
        expect(Yabeda.realtime_usage.contract_usage_duration).to have_received(:measure).with({caller: "alerts", path: "events"}, anything)
      end
    end
  end

  context "with a lifetime alert, right after February closed" do
    let(:now) { Time.zone.parse("2027-03-01 00:05:00") }
    let(:last_processed_at) { Time.zone.parse("2027-02-28 12:00:00") }
    # Evaluated last on Feb 28, at January's billed event + February's 2 events
    let(:alert) do
      create(:contract_usage_units_alert, :lifetime, organization:, contract_external_id: contract.external_id, product:,
        thresholds: [3], previous_value: 1 + 2, last_processed_at:)
    end

    before do
      bill("2027-01-01", "2027-02-01", 1)
      record_alarm(alert.thresholds.sole)
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse("2027-03-01 00:01:00"))
    end

    it "holds the alert while February waits for the billing run, and deletes the activity" do
      expect(result).to be_success

      expect(Contracts::CurrentUsageService).not_to have_received(:call!)
      expect(alert.reload).to have_attributes(previous_value: 3, last_processed_at:)
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(contract_activity_kept?).to be(false)
    end

    it "evaluates it on the activity the billing run tracks once February is billed, without a reset (QA 2)" do
      described_class.call!(contract_activity:)

      # The billing run bills February, moves the clock and tracks the contract again
      travel_to(Time.zone.parse("2027-03-01 01:17:00"))
      bill("2027-02-01", "2027-03-01", 2)
      contract_rate_card.update!(next_billing_at: Time.zone.parse("2027-04-01"))
      billed_activity = create(:contract_activity, organization:, contract:, enqueued: true, enqueued_at: Time.current)
      described_class.call!(contract_activity: billed_activity)

      expect(alert.all_triggered_alerts.count).to eq(1) # the alarm of Feb 28
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(alert.reload).to have_attributes(
        previous_value: 1 + 2 + 1, # January and February billed + the Mar 1 event
        last_processed_at: Time.zone.parse("2027-03-01 01:17:00")
      )
      expect(UsageMonitoring::ContractActivity.where(contract:)).to be_empty
    end

    context "with a contract-interval alert" do
      let(:interval_alert) do
        create(:contract_usage_units_alert, organization:, contract_external_id: contract.external_id, product:, thresholds: [1])
      end

      before { interval_alert }

      it "evaluates it on the March window and holds only the lifetime alert" do
        expect(result).to be_success

        expect(interval_alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 1) # the Mar 1 event
        expect(alert.reload).to have_attributes(previous_value: 3, last_processed_at:)
        expect(contract_activity_kept?).to be(false)
      end

      it "keeps the activity that the billing run tracks while the usage is read" do
        allow(Contracts::CurrentUsageService).to receive(:call!).and_wrap_original do |original, **args|
          original.call(**args).tap do
            UsageMonitoring::TrackLifetimeAlertActivitiesService.call!(organization:, contracts: Contract.where(id: contract.id))
          end
        end

        expect(result).to be_success

        expect(contract_activity_kept?).to be(false)
        expect(UsageMonitoring::ContractActivity.where(contract:).sole).to have_attributes(enqueued: false)
      end
    end

    context "when only a fixed card waits for the billing run" do
      let(:fixed_rate_card) { create(:rate_card, :with_rate, organization:, product: create(:product, :fixed, organization:)) }

      before do
        bill("2027-02-01", "2027-03-01", 2)
        contract_rate_card.update!(next_billing_at: Time.zone.parse("2027-04-01"))
        create(:contract_rate_card, organization:, contract:, rate_card: fixed_rate_card,
          effective_date: Date.new(2027, 1, 1), next_billing_at: Time.zone.parse("2027-03-01"))
      end

      it "evaluates the alert, which does not read that card" do
        expect(result).to be_success

        expect(alert.reload).to have_attributes(previous_value: 1 + 2 + 1, last_processed_at: now) # billed + the Mar 1 event
      end
    end
  end

  context "when an invoice counted by a lifetime alert is voided" do
    let(:january_invoice) { create(:invoice, organization:, customer:, status: :finalized) }
    # Evaluated last at January's billed event + February's 2 events
    let(:alert) do
      create(:contract_usage_units_alert, :lifetime, organization:, contract_external_id: contract.external_id, product:,
        thresholds: [3], previous_value: 1 + 2)
    end

    before do
      bill("2027-01-01", "2027-02-01", 1, invoice: january_invoice)
      record_alarm(alert.thresholds.sole)
    end

    it "resolves the threshold the value went back under (QA 11)" do
      Invoices::VoidService.call!(invoice: january_invoice)
      described_class.call!(contract_activity: UsageMonitoring::ContractActivity.find_by!(contract:))

      resolved = alert.all_triggered_alerts.find_by!(kind: :resolved)
      expect(resolved).to have_attributes(
        resolution_reason: "recovered", previous_value: 3, current_value: 2, # February's 2 events, without January
        in_alarm_thresholds: [], fully_resolved: true
      )
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.resolved", resolved)
    end
  end

  context "when two activity jobs evaluate the contract" do
    let(:next_contract_activity) { create(:contract_activity, organization:, contract:, enqueued: true) }

    context "with a February 4 rate change between evaluations" do
      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-04"),
          rate_properties: {"amount" => "5"})
        travel_to(Time.zone.parse("2027-02-03 12:00:00"))
        described_class.call!(contract_activity:)
        travel_to(now)
      end

      it "keeps the cycle baseline and crosses the second threshold" do
        described_class.call!(contract_activity: next_contract_activity)

        trigger = alert.triggered_alerts.find_by!(triggered_at: now)
        expect(trigger).to have_attributes(previous_value: 1, current_value: 2)
        expect(trigger.crossed_thresholds.pluck("code")).to eq(["warn2"])
        expect(alert.reload.previous_windows).to eq(product.id => window("2027-02-01", 2))
      end

      context "with segment billing" do
        let(:billing_scope) { :segment }

        it "resets the baseline and crosses the first threshold again" do
          described_class.call!(contract_activity: next_contract_activity)

          trigger = alert.triggered_alerts.find_by!(triggered_at: now)
          expect(trigger).to have_attributes(previous_value: 0, current_value: 1)
          expect(trigger.crossed_thresholds.pluck("code")).to eq(["warn1"])
          expect(alert.reload.previous_windows).to eq(product.id => window("2027-02-04", 1))
        end
      end
    end

    it "sends one webhook for the crossing (B6)" do
      described_class.call!(contract_activity:)
      travel(1.minute)
      described_class.call!(contract_activity: next_contract_activity)

      triggered = alert.all_triggered_alerts.sole
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", triggered)
      expect(alert.reload).to have_attributes(previous_value: 2, last_processed_at: now + 1.minute)
    end

    context "when the job that measured first finishes last" do
      it "skips its older usage and sends one webhook for the crossing (B6)" do
        travel(1.minute)
        described_class.call!(contract_activity: next_contract_activity)
        travel_to(now)
        described_class.call!(contract_activity:)

        triggered = alert.all_triggered_alerts.sole
        expect(triggered.triggered_at).to eq(now + 1.minute)
        expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", triggered)
        expect(alert.reload).to have_attributes(previous_value: 2, last_processed_at: now + 1.minute)
      end
    end
  end

  context "with alerts of other contracts" do
    let(:other_contract_alert) { create(:contract_usage_units_alert, organization:, product:, thresholds: [1]) }
    let(:other_organization_alert) do
      other_organization = create(:organization, feature_flags: %w[product_catalog])
      create(:contract_usage_amount_alert, organization: other_organization, contract_external_id: contract.external_id, thresholds: [1])
    end

    before do
      other_contract_alert
      other_organization_alert
    end

    it "evaluates only the alerts of the contract" do
      expect(result).to be_success

      expect(alert.reload.last_processed_at).to eq(now)
      [other_contract_alert, other_organization_alert].each do |other_alert|
        expect(other_alert.reload).to have_attributes(previous_value: 0, previous_windows: {}, last_processed_at: nil)
        expect(other_alert.all_triggered_alerts).to be_empty
      end
    end
  end

  %i[draft pending terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:inactive_contract) { create(:contract, status, organization:, customer:) }
      let(:contract_activity) { create(:contract_activity, organization:, contract: inactive_contract, enqueued: true) }
      let(:alert) do
        create(:contract_usage_units_alert, organization:, contract_external_id: inactive_contract.external_id, product:, thresholds: [1])
      end

      it "deletes the contract activity without evaluating the alerts, which stay" do
        expect(result).to be_success

        expect(contract_activity_kept?).to be(false)
        expect(Contracts::CurrentUsageService).not_to have_received(:call!)
        expect(alert.reload).to have_attributes(deleted_at: nil, previous_value: 0, last_processed_at: nil)
      end
    end
  end

  context "when the contract has no alert" do
    let(:alert) { nil }

    it "deletes the contract activity without reading the usage" do
      expect(result).to be_success

      expect(contract_activity_kept?).to be(false)
      expect(Contracts::CurrentUsageService).not_to have_received(:call!)
    end
  end

  context "when the only alert of the contract is deleted" do
    before { alert.discard! }

    it "deletes the contract activity without reading the usage" do
      expect(result).to be_success

      expect(contract_activity_kept?).to be(false)
      expect(Contracts::CurrentUsageService).not_to have_received(:call!)
      expect(alert.reload).to have_attributes(previous_value: 0, last_processed_at: nil)
    end
  end

  context "when the evaluation of an alert fails" do
    let(:failing_alert) do
      create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, thresholds: [300])
    end

    before do
      failing_alert
      allow(UsageMonitoring::ProcessAlertService).to receive(:call!).and_wrap_original do |method, **args|
        raise ActiveRecord::LockWaitTimeout if args[:alert] == failing_alert

        method.call(**args)
      end
    end

    it "evaluates the other alerts, deletes the contract activity and raises the error" do
      expect { result }.to raise_error(ActiveRecord::LockWaitTimeout)

      expect(alert.reload).to have_attributes(previous_value: 2, last_processed_at: now)
      expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", alert.all_triggered_alerts.sole)
      expect(failing_alert.reload).to have_attributes(previous_value: 0, last_processed_at: nil)
      expect(contract_activity_kept?).to be(false)
    end
  end

  context "when the usage cannot be read" do
    before { allow(Contracts::CurrentUsageService).to receive(:call!).and_raise(ActiveRecord::QueryCanceled) }

    it "evaluates nothing, deletes the contract activity and raises the error, as for subscriptions" do
      expect { result }.to raise_error(ActiveRecord::QueryCanceled)

      expect(alert.reload).to have_attributes(previous_value: 0, last_processed_at: nil)
      expect(alert.all_triggered_alerts).to be_empty
      expect(contract_activity_kept?).to be(false)
    end

    it "lets the next wake-up track the contract again" do
      expect { result }.to raise_error(ActiveRecord::QueryCanceled)

      expect { UsageMonitoring::TrackContractActivityService.call(contract:) }
        .to change(UsageMonitoring::ContractActivity, :count).by(1)
    end
  end
end
