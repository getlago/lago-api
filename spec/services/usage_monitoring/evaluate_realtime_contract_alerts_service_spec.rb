# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::EvaluateRealtimeContractAlertsService, clickhouse: {clean_before: true} do
  subject(:result) { described_class.call(contract:, codes:, watermark_ms:) }

  include_context "with realtime usage availability"

  let(:organization) do
    create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: %w[product_catalog realtime_usage realtime_usage_alerts])
  end
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let(:billable_metric) { create(:billable_metric, organization:, code: "api_calls", aggregation_type: :count_agg) }
  let(:product) { create(:product, :metered, organization:, billable_metric:) }

  let(:now) { Time.zone.parse("2027-02-10 12:00:00") }
  let(:watermark) { now - 2.seconds }
  let(:watermark_ms) { (watermark.to_f * 1000).to_i }
  let(:codes) { [billable_metric.code] }

  let(:product_alert) do
    create(:contract_usage_units_alert, organization:, contract_external_id: contract.external_id, product:, thresholds: [5])
  end

  # A monthly card at 2 EUR per event from Jan 1, set up before the February segment so the buckets can serve it
  def add_card(product, **card_attributes)
    rate_card = create(:rate_card, organization:, product:, currency: "EUR", **card_attributes)
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "2"})
    create(:contract_rate_card, organization:, contract:, rate_card:, created_at: Time.zone.parse("2027-01-15"),
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end

  def add_bucket(product, units:)
    create(:clickhouse_product_usage_bucket, contract:, product:, aggregation_type: "count",
      bucket: Time.zone.parse("2027-02-10 12:00:00"), last_event_at: watermark, last_ingested_at: watermark,
      units:, events_count: units.to_i)
  end

  before do
    ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
    travel_to(now)
    add_card(product)
    add_bucket(product, units: "5.0")
    product_alert

    allow(RealtimeUsage::WaitForBucketsService).to receive(:call).and_call_original
    allow(Contracts::CurrentUsageService).to receive(:call!).and_call_original
  end

  after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

  it "evaluates the alert on the buckets, which hold an event the events store lacks" do
    expect(result).to have_attributes(outcome: :evaluated, reason: nil)

    triggered = product_alert.all_triggered_alerts.sole
    expect(triggered).to have_attributes(contract:, previous_value: 0, current_value: 5)
    expect(SendWebhookJob).to have_been_enqueued.once.with("alert.triggered", triggered)
    expect(product_alert.reload).to have_attributes(previous_value: 5, last_processed_at: now)
  end

  context "when the usage window opened before the buckets cover it" do
    before { organization.update!(realtime_usage_serving_starts_at: now) }

    it "leaves the alerts to the sweep" do
      expect(result).to have_attributes(outcome: :skipped, reason: :events_path)

      expect(product_alert.all_triggered_alerts).to be_empty
    end
  end

  it "reads the usage with sequential consistency" do
    consistency = nil
    allow(Contracts::CurrentUsageService).to receive(:call!).and_wrap_original do |method, **args|
      consistency = Clickhouse::BaseRecord.connection.select_value("SELECT getSetting('select_sequential_consistency')").to_i
      method.call(**args)
    end

    result

    expect(consistency).to eq(1)
  end

  it "waits for the buckets of the contract to reach the watermark" do
    result

    expect(RealtimeUsage::WaitForBucketsService).to have_received(:call).with(
      organization_id: organization.id,
      pending: {contract.id => watermark_ms},
      lane: :contract_usage_alerts,
      source: :contract,
      log_context: {contract_id: contract.id}
    )
  end

  it "prices only the product of the alert" do
    result

    expect(Contracts::CurrentUsageService).to have_received(:call!).with(hash_including(filters: {product_ids: [product.id]}))
  end

  context "with a contract-wide alert and an alert on another product" do
    let(:other_product) { create(:product, :metered, organization:, billable_metric: create(:billable_metric, organization:, code: "storage")) }
    let(:contract_wide_alert) do
      create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, thresholds: [1000])
    end
    let(:other_product_alert) do
      create(:contract_usage_units_alert, organization:, contract_external_id: contract.external_id, product: other_product, thresholds: [1])
    end

    before do
      contract_wide_alert
      other_product_alert
    end

    it "evaluates those the triggered metric moves, on one usage read" do
      expect(result.outcome).to eq(:evaluated)

      expect(Contracts::CurrentUsageService).to have_received(:call!).with(hash_including(filters: {})).once
      expect(product_alert.reload.last_processed_at).to eq(now)
      expect(contract_wide_alert.reload).to have_attributes(previous_value: 1000, last_processed_at: now) # 5 units at 2 EUR
      expect(other_product_alert.reload.last_processed_at).to be_nil
    end
  end

  context "with a pay in advance product, which reads its events" do
    let(:events_product) { create(:product, :metered, organization:, billable_metric: create(:billable_metric, organization:, code: "storage")) }
    let(:contract_wide_alert) do
      create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, thresholds: [1])
    end

    before do
      add_card(events_product, billing_timing: :advance)
      contract_wide_alert
    end

    it "leaves the alerts reading it to the sweep and evaluates the others" do
      expect(result).to have_attributes(outcome: :partial, reason: :events_path)

      expect(product_alert.reload).to have_attributes(previous_value: 5, last_processed_at: now)
      expect(contract_wide_alert.reload).to have_attributes(previous_value: 0, last_processed_at: nil)
      expect(contract_wide_alert.all_triggered_alerts).to be_empty
    end
  end

  context "with a fixed card and a rate change later in the cycle, whose segment has no usage yet" do
    let(:contract_wide_alert) do
      create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, thresholds: [1000])
    end

    before do
      create(:rate_card_rate, organization:, rate_card: contract.applied_rate_cards.sole.rate_card,
        effective_from: Time.zone.parse("2027-02-20"), rate_properties: {"amount" => "3"})
      add_card(create(:product, :fixed, organization:))
      contract_wide_alert
    end

    it "evaluates the contract-wide alert, on the metered usage so far" do
      expect(result).to have_attributes(outcome: :evaluated, reason: nil)

      expect(contract_wide_alert.reload).to have_attributes(previous_value: 1000, last_processed_at: now) # 5 units at 2 EUR
    end
  end

  context "when the whole usage is read from the events" do
    before { contract.applied_rate_cards.update_all(created_at: now) } # rubocop:disable Rails/SkipsModelValidations

    it "leaves every alert to the sweep" do
      expect(result).to have_attributes(outcome: :skipped, reason: :events_path)

      expect(product_alert.reload.last_processed_at).to be_nil
      expect(product_alert.all_triggered_alerts).to be_empty
    end
  end

  context "with a lifetime alert" do
    let(:product_alert) do
      create(:contract_usage_units_alert, :lifetime, organization:, contract_external_id: contract.external_id, product:, thresholds: [5])
    end

    # Billed in arrears, so the clock of the card is due at the end of February
    before { contract.applied_rate_cards.sole.update!(next_billing_at: Time.zone.parse("2027-03-01")) }

    it "evaluates it on the buckets" do
      expect(result).to have_attributes(outcome: :evaluated, reason: nil)

      expect(product_alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 5)
      expect(product_alert.reload).to have_attributes(previous_value: 5, last_processed_at: now)
    end

    context "when a closed period waits for the billing run" do
      before { contract.applied_rate_cards.sole.update!(next_billing_at: now - 1.hour) }

      it "leaves it to the sweep without reading the usage" do
        expect(result).to have_attributes(outcome: :skipped, reason: :billing_pending)

        expect(Contracts::CurrentUsageService).not_to have_received(:call!)
        expect(product_alert.reload.last_processed_at).to be_nil
        expect(product_alert.all_triggered_alerts).to be_empty
      end

      context "with a contract-interval alert" do
        let(:interval_alert) do
          create(:contract_usage_units_alert, organization:, contract_external_id: contract.external_id, product:, thresholds: [5])
        end

        before { interval_alert }

        it "evaluates the interval alert and leaves the lifetime one to the sweep" do
          expect(result).to have_attributes(outcome: :partial, reason: :billing_pending)

          expect(interval_alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 5)
          expect(product_alert.reload.last_processed_at).to be_nil
        end

        context "with a contract-wide alert on a pay in advance product, which reads its events" do
          let(:contract_wide_alert) do
            create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, thresholds: [1])
          end

          before do
            add_card(create(:product, :metered, organization:, billable_metric: create(:billable_metric, organization:, code: "storage")),
              billing_timing: :advance)
            contract_wide_alert
          end

          it "gives the events path as the reason" do
            expect(result).to have_attributes(outcome: :partial, reason: :events_path)

            expect(interval_alert.all_triggered_alerts.sole).to have_attributes(previous_value: 0, current_value: 5)
            expect(contract_wide_alert.reload.last_processed_at).to be_nil
            expect(product_alert.reload.last_processed_at).to be_nil
          end
        end
      end
    end
  end

  context "when the buckets do not reach the watermark in time" do
    before do
      allow(RealtimeUsage::WaitForBucketsService).to receive(:call)
        .and_return(RealtimeUsage::WaitForBucketsService::Result.new.tap { it.reason = :bucket_wait_timeout })
    end

    it "returns the reason without reading the usage" do
      expect(result).to have_attributes(outcome: :skipped, reason: :bucket_wait_timeout)

      expect(Contracts::CurrentUsageService).not_to have_received(:call!)
      expect(product_alert.reload.last_processed_at).to be_nil
    end
  end

  context "when no alert can move" do
    let(:codes) { ["storage"] }

    it "returns no_alert without waiting" do
      expect(result).to have_attributes(outcome: :skipped, reason: :no_alert)

      expect(RealtimeUsage::WaitForBucketsService).not_to have_received(:call)
    end
  end

  context "with an alert of another organization on the same contract external id" do
    let(:product_alert) do
      create(:contract_usage_amount_alert, organization: create(:organization), contract_external_id: contract.external_id)
    end

    it "returns no_alert" do
      expect(result).to have_attributes(outcome: :skipped, reason: :no_alert)
    end
  end

  context "when the evaluation of an alert fails" do
    let(:failing_alert) do
      create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id, created_at: 1.day.ago)
    end

    before do
      failing_alert
      allow(UsageMonitoring::ProcessAlertService).to receive(:call!).and_wrap_original do |method, **args|
        raise ActiveRecord::LockWaitTimeout if args[:alert] == failing_alert

        method.call(**args)
      end
    end

    it "evaluates the other alerts, then raises" do
      expect { result }.to raise_error(ActiveRecord::LockWaitTimeout)

      expect(product_alert.reload).to have_attributes(previous_value: 5, last_processed_at: now)
      expect(failing_alert.reload.last_processed_at).to be_nil
    end
  end
end
