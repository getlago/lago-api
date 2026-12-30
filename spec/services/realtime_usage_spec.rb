# frozen_string_literal: true

require "rails_helper"

RSpec.describe RealtimeUsage do
  describe ".enabled?" do
    subject(:enabled) { described_class.enabled?(organization) }

    let(:organization) do
      create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"])
    end

    include_context "with realtime usage availability"

    it { expect(enabled).to be(true) }

    context "when the organization flag is off" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it { expect(enabled).to be(false) }
    end

    context "when the organization only ingests" do
      let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["realtime_usage"]) }

      it { expect(enabled).to be(false) }
    end

    context "when the organization still reads the postgres events store" do
      let(:organization) { create(:organization, :serving_realtime_usage, feature_flags: ["realtime_usage"]) }

      it "refuses, because the buckets and the postgres events would disagree" do
        expect(enabled).to be(false)
      end
    end

    context "when the kill switch is off" do
      let(:realtime_usage_enabled) { nil }

      it { expect(enabled).to be(false) }
    end

    context "when the kill switch is set to false" do
      let(:realtime_usage_enabled) { "false" }

      it { expect(enabled).to be(false) }
    end

    context "when clickhouse is not available" do
      let(:clickhouse_enabled) { nil }

      it { expect(enabled).to be(false) }
    end

    context "without a premium license" do
      let(:premium_license) { false }

      it { expect(enabled).to be(false) }
    end

    context "with an active store override" do
      it "refuses, so the clickhouse migration keeps comparing two event stores" do
        Events::Stores::StoreFactory.with_override(store_class: Events::Stores::ClickhouseStore) do
          expect(described_class.enabled?(organization)).to be(false)
        end
      end
    end

    context "with a forced gate" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }
      let(:realtime_usage_enabled) { nil }

      it "opens the organization flag and the kill switch" do
        described_class.with_forced_gate do
          expect(described_class.enabled?(organization)).to be(true)
        end

        expect(enabled).to be(false)
      end

      context "without a premium license" do
        let(:premium_license) { false }

        it "keeps refusing, because the license is not part of the gate" do
          described_class.with_forced_gate do
            expect(described_class.enabled?(organization)).to be(false)
          end
        end
      end

      context "when the organization still reads the postgres events store" do
        let(:organization) { create(:organization) }

        it "keeps refusing, because the store is not part of the gate" do
          described_class.with_forced_gate do
            expect(described_class.enabled?(organization)).to be(false)
          end
        end
      end
    end
  end

  describe ".covers?" do
    subject(:covered) { described_class.covers?(organization, window_start) }

    let(:organization) do
      build_stubbed(
        :organization,
        realtime_usage_ingestion_started_at: ingestion_started_at,
        realtime_usage_serving_starts_at: serving_starts_at
      )
    end
    let(:ingestion_started_at) { Time.utc(2026, 12, 1, 10) }
    let(:serving_starts_at) { Time.utc(2026, 12, 3) }
    let(:window_start) { serving_starts_at }

    it { expect(covered).to be(true) }

    context "when the window opens just before serving starts" do
      let(:window_start) { serving_starts_at - 1.second }

      it { expect(covered).to be(false) }
    end

    context "without a window start" do
      let(:window_start) { nil }

      it { expect(covered).to be(false) }
    end

    context "when serving was set before the ingestion is an hour old" do
      let(:serving_starts_at) { ingestion_started_at }
      let(:window_start) { ingestion_started_at + 30.minutes }

      it { expect(covered).to be(false) }

      it "covers the windows opened from one hour after the ingestion started" do
        expect(described_class.covers?(organization, ingestion_started_at + 1.hour)).to be(true)
      end
    end

    context "when serving is set without an ingestion date" do
      let(:ingestion_started_at) { nil }

      it { expect(covered).to be(false) }
    end

    context "when serving is not opened" do
      let(:serving_starts_at) { nil }
      let(:window_start) { ingestion_started_at + 1.month }

      it { expect(covered).to be(false) }

      it "covers the window under the forced gate, so parity can run before serving" do
        described_class.with_forced_gate { expect(covered).to be(true) }
      end
    end

    context "with a forced gate" do
      around { |example| described_class.with_forced_gate { example.run } }

      context "when the window opens one hour after the ingestion started" do
        let(:window_start) { Time.utc(2026, 12, 1, 11) }

        it { expect(covered).to be(true) }
      end

      context "when the window opens within the hour after the ingestion started" do
        let(:window_start) { Time.utc(2026, 12, 1, 10, 59, 59) }

        it { expect(covered).to be(false) }
      end

      context "when the organization does not ingest" do
        let(:ingestion_started_at) { nil }

        it { expect(covered).to be(false) }
      end
    end
  end

  describe ".covers_current_window?" do
    subject(:covered) { described_class.covers_current_window?(subscription) }

    let(:organization) do
      create(:organization, realtime_usage_ingestion_started_at: Time.utc(2024, 1, 1), realtime_usage_serving_starts_at: serving_starts_at)
    end
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
    let(:plan) { create(:plan, organization:, interval: "monthly") }
    let(:subscription) do
      create(:subscription, organization:, customer:, plan:, billing_time: :calendar, started_at: Time.utc(2024, 6, 1))
    end
    let(:serving_starts_at) { Time.utc(2026, 12, 1, 5) } # 1 December, 00:00 in New York

    before { travel_to(Time.utc(2026, 12, 17)) }

    it "is true when the charge window of the customer's month opens as serving starts" do
      expect(covered).to be(true)
    end

    context "when serving starts just after the window opened" do
      let(:serving_starts_at) { Time.utc(2026, 12, 1, 5, 0, 1) }

      it { expect(covered).to be(false) }

      it "is true from the next period" do
        travel_to(Time.utc(2027, 1, 2)) { expect(covered).to be(true) }
      end
    end

    context "with a yearly plan" do
      let(:plan) { create(:plan, organization:, interval: "yearly", bill_charges_monthly:) }
      let(:bill_charges_monthly) { false }

      it "waits for the yearly window" do
        expect(covered).to be(false)
      end

      context "when its charges are billed monthly" do
        let(:bill_charges_monthly) { true }

        it { expect(covered).to be(true) }
      end

      context "when serving opened longer ago than a year and the margin" do
        let(:serving_starts_at) { Time.utc(2026, 12, 17) - 368.days }

        it "does not compute the window" do
          allow(Subscriptions::DatesService).to receive(:new_instance).and_call_original

          expect(covered).to be(true)
          expect(Subscriptions::DatesService).not_to have_received(:new_instance)
        end
      end
    end

    context "when serving opened longer ago than a month and the margin" do
      let(:serving_starts_at) { Time.utc(2026, 12, 17) - 33.days }

      it "does not compute the window" do
        allow(Subscriptions::DatesService).to receive(:new_instance).and_call_original

        expect(covered).to be(true)
        expect(Subscriptions::DatesService).not_to have_received(:new_instance)
      end
    end

    context "when serving opened within the longest window of the plan" do
      let(:serving_starts_at) { Time.utc(2026, 12, 17) - 33.days + 1.second }

      it "computes the window" do
        allow(Subscriptions::DatesService).to receive(:new_instance).and_call_original

        expect(covered).to be(true)
        expect(Subscriptions::DatesService).to have_received(:new_instance)
      end
    end

    context "when the subscription started after serving opened" do
      let(:subscription) do
        create(:subscription, organization:, customer:, plan:, billing_time: :calendar, started_at: Time.utc(2026, 12, 10))
      end

      it "does not compute the window" do
        allow(Subscriptions::DatesService).to receive(:new_instance).and_call_original

        expect(covered).to be(true)
        expect(Subscriptions::DatesService).not_to have_received(:new_instance)
      end
    end

    context "when serving is not open" do
      let(:serving_starts_at) { nil }

      it { expect(covered).to be(false) }
    end
  end

  describe ".consistent_reads", clickhouse: true do
    def sequential_consistency
      Clickhouse::BaseRecord.connection.select_value("SELECT getSetting('select_sequential_consistency')").to_i
    end

    it "reads with sequential consistency inside the block only" do
      inside = described_class.consistent_reads { sequential_consistency }

      expect(inside).to eq(1)
      expect(sequential_consistency).to eq(0)
    end
  end

  describe ".alerts_enabled?" do
    subject(:enabled) { described_class.alerts_enabled?(organization) }

    let(:organization) do
      create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: %w[realtime_usage realtime_usage_alerts])
    end
    let(:alerts_enabled) { "true" }

    include_context "with realtime usage availability"

    before { ENV["LAGO_REALTIME_USAGE_ALERTS_ENABLED"] = alerts_enabled }

    after { ENV["LAGO_REALTIME_USAGE_ALERTS_ENABLED"] = nil }

    it { expect(enabled).to be(true) }

    context "when the alerts kill switch is off" do
      let(:alerts_enabled) { nil }

      it { expect(enabled).to be(false) }
    end

    context "when the alerts kill switch is set to false" do
      let(:alerts_enabled) { "false" }

      it { expect(enabled).to be(false) }
    end

    context "when the organization flag is off" do
      let(:organization) { create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: ["realtime_usage"]) }

      it { expect(enabled).to be(false) }
    end

    context "when realtime usage is off for the organization" do
      let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["realtime_usage_alerts"]) }

      it "refuses, because the alerts would wait for buckets nothing reads" do
        expect(enabled).to be(false)
      end
    end
  end

  describe ".recurring_sum_enabled?" do
    subject(:enabled) { described_class.recurring_sum_enabled?(organization) }

    let(:organization) { create(:organization, feature_flags: ["realtime_usage_recurring_sum"]) }

    it { expect(enabled).to be(true) }

    context "when the organization flag is off" do
      let(:organization) { create(:organization) }

      it { expect(enabled).to be(false) }

      it "opens under a forced gate, as the parity task compares recurring charges too" do
        described_class.with_forced_gate do
          expect(described_class.recurring_sum_enabled?(organization)).to be(true)
        end
      end
    end
  end

  describe ".recurring_charge?" do
    let(:charge) { build(:standard_charge, billable_metric:) }

    context "with a recurring metric" do
      let(:billable_metric) { build(:sum_billable_metric, :recurring) }

      it { expect(described_class.recurring_charge?(charge)).to be(true) }
    end

    context "with a metric that restarts every period" do
      let(:billable_metric) { build(:sum_billable_metric) }

      it { expect(described_class.recurring_charge?(charge)).to be(false) }
    end
  end

  describe ".with_forced_gate" do
    it "opens the gate for the duration of the block only" do
      described_class.with_forced_gate do
        expect(described_class.forced_gate?).to be(true)
      end

      expect(described_class.forced_gate?).to be(false)
    end

    it "closes the gate when the block raises" do
      expect { described_class.with_forced_gate { raise "boom" } }.to raise_error("boom")
      expect(described_class.forced_gate?).to be(false)
    end

    it "refuses to nest, so a forgotten gate cannot outlive its block" do
      described_class.with_forced_gate do
        expect { described_class.with_forced_gate { nil } }.to raise_error("RealtimeUsage gate already forced")
      end
    end
  end

  describe ".billing_segment_unsupported_reason" do
    subject(:reason) { described_class.billing_segment_unsupported_reason(metered_item) }

    let(:organization) { create(:organization) }
    let(:billable_metric) { create(:sum_billable_metric, organization:) }
    let(:product) { create(:product, :metered, organization:, billable_metric:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:rate_model) { "standard" }
    let(:rate_card_rate) { build(:rate_card_rate, organization:, rate_card:, rate_model:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, rate_card:) }
    let(:billing_segment) { build(:billing_segment, organization:, contract_rate_card:, rate_card_rate:) }
    let(:metered_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:) }

    it "serves an arrears card on a supported model and metric" do
      expect(reason).to be_nil
      expect(described_class.supported_billing_segment?(metered_item)).to be(true)
    end

    context "with a percentage rate" do
      let(:rate_model) { "percentage" }

      it { expect(reason).to eq("unsupported_charge_model") }
    end

    context "with an aggregation the buckets cannot recompose" do
      let(:billable_metric) { create(:unique_count_billable_metric, organization:) }

      it { expect(reason).to eq("unsupported_aggregation_type") }
    end

    context "with a card billed in advance" do
      let(:rate_card) { create(:rate_card, :advance, organization:, product:) }

      it { expect(reason).to eq("pay_in_advance") }
    end

    context "with a prorated card" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:rate_card) { create(:rate_card, organization:, product:, proration: true) }

      it { expect(reason).to eq("prorated") }
    end

    context "with a recurring metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      it "reads events even with recurring sums on, as the product buckets hold no snapshot" do
        organization.enable_feature_flag!(:realtime_usage_recurring_sum)

        expect(reason).to eq("recurring_metric")
      end
    end
  end

  describe ".buckets_complete_from" do
    subject(:complete_from) { described_class.buckets_complete_from(subscription, charges) }

    let(:started_at) { Time.zone.parse("2026-12-01 10:00:00") }
    let(:charges) { [build_stubbed(:standard_charge, created_at: started_at - 1.month)] }
    let(:subscription) do
      build_stubbed(:subscription, started_at:, created_at: started_at, start_recorded_at: started_at + 20.minutes)
    end

    it "ceils the change plus the margin to the next wall" do
      expect(complete_from).to eq(started_at + 45.minutes) # 10:20 + 15 min = 10:35, ceiled to 10:45
    end

    context "when the change plus the margin lands on a wall" do
      let(:subscription) do
        build_stubbed(:subscription, started_at:, created_at: started_at, start_recorded_at: started_at + 15.minutes)
      end

      it { is_expected.to eq(started_at + 30.minutes) }
    end

    context "when the change was not recorded" do
      let(:subscription) do
        build_stubbed(:subscription, started_at:, created_at: started_at + 2.hours, start_recorded_at: nil)
      end

      it "starts from its creation, which wrote its backdated start" do
        expect(complete_from).to eq(started_at + 2.hours + 15.minutes) # 12:00 + 15 min
      end

      context "when it started a fraction of a second after its creation" do
        let(:subscription) do
          build_stubbed(:subscription, started_at:, created_at: started_at - 0.5.seconds, start_recorded_at: nil)
        end

        it "starts from its creation, which wrote its start" do
          expect(complete_from).to eq(started_at + 15.minutes) # 09:59:59.5 + 15 min, ceiled to 10:15
        end
      end

      context "when it was activated after its creation" do
        let(:subscription) do
          build_stubbed(:subscription, started_at:, created_at: started_at - 2.days, start_recorded_at: nil)
        end

        it "starts from its start, plus one hour" do
          expect(complete_from).to eq(started_at + 1.hour + 15.minutes) # 10:00 + 1 h + 15 min
        end
      end
    end

    context "when a charge was created after the change" do
      let(:charges) do
        [build_stubbed(:standard_charge, created_at: started_at - 1.month), build_stubbed(:standard_charge, created_at: started_at + 2.hours)]
      end

      it "starts from the latest charge creation" do
        expect(complete_from).to eq(started_at + 2.hours + 15.minutes) # 12:00 + 15 min lands on a wall
      end
    end
  end

  describe ".supported_charge?" do
    subject(:supported) { described_class.supported_charge?(charge) }

    let(:organization) { create(:organization) }
    let(:billable_metric) { create(:billable_metric, organization:) }
    let(:charge) { build(:standard_charge, billable_metric:) }

    it "serves a count_agg standard charge" do
      expect(supported).to be(true)
    end

    context "with a sum_agg metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:) }

      it { expect(supported).to be(true) }
    end

    context "with a max_agg metric" do
      let(:billable_metric) { create(:max_billable_metric, organization:) }

      it { expect(supported).to be(true) }
    end

    context "with a latest_agg metric" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }

      it { expect(supported).to be(true) }
    end

    context "with a latest_agg metric on a graduated_percentage charge" do
      let(:billable_metric) { create(:latest_billable_metric, organization:) }
      let(:charge) { build(:graduated_percentage_charge, billable_metric:) }

      it "cannot exist, the charge properties validation rejecting the pair" do
        expect(charge).not_to be_valid
      end
    end

    context "with an aggregation the buckets cannot recompose" do
      let(:billable_metric) { create(:unique_count_billable_metric, organization:) }

      it { expect(supported).to be(false) }
    end

    context "with a percentage charge model" do
      let(:charge) { build(:percentage_charge, billable_metric:) }

      it "is not served, because it walks individual events for running totals" do
        expect(supported).to be(false)
      end
    end

    context "with a graduated charge model" do
      let(:charge) { build(:graduated_charge, billable_metric:) }

      it { expect(supported).to be(true) }
    end

    context "when pay_in_advance" do
      let(:charge) { build(:standard_charge, billable_metric:, pay_in_advance: true) }

      it { expect(supported).to be(false) }
    end

    context "when prorated" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
      let(:charge) { build(:standard_charge, billable_metric:, prorated: true) }

      it { expect(supported).to be(false) }
    end

    context "with a recurring metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }

      it { expect(supported).to be(false) }

      context "when the recurring sum flag is on" do
        let(:organization) { create(:organization, feature_flags: ["realtime_usage_recurring_sum"]) }

        it { expect(supported).to be(true) }

        context "when prorated" do
          let(:charge) { build(:standard_charge, billable_metric:, prorated: true) }

          it { expect(supported).to be(false) }
        end

        context "when pay_in_advance" do
          let(:charge) { build(:standard_charge, billable_metric:, pay_in_advance: true) }

          it { expect(supported).to be(false) }
        end
      end

      context "with a forced gate" do
        it "is supported, so the parity task compares it" do
          described_class.with_forced_gate do
            expect(described_class.supported_charge?(charge)).to be(true)
          end
        end
      end
    end

    context "with an expression metric" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, expression: "event.properties.value * 2") }

      it "is served, because the pipeline evaluates the expression before bucketing" do
        expect(supported).to be(true)
      end
    end

    context "with a charge accepting a target wallet" do
      let(:charge) { build(:standard_charge, billable_metric:, accepts_target_wallet: true) }

      it "is supported" do
        expect(supported).to be(true)
      end
    end

    context "with a count_agg charge carrying free units" do
      let(:charge) do
        build(:standard_charge, billable_metric:, properties: {"amount" => "5", "free_units" => 10})
      end

      it "stays served, because count computes its running total in Ruby" do
        expect(supported).to be(true)
      end
    end
  end

  describe ".wallet_charge_changed_since?" do
    subject(:changed) { described_class.wallet_charge_changed_since?(charge, period_start) }

    let(:period_start) { Time.zone.parse("2026-11-01") }
    let(:accepts_target_wallet) { true }
    let(:updated_at) { period_start + 1.second }
    let(:charge) { build_stubbed(:standard_charge, accepts_target_wallet:, updated_at:) }

    it { expect(changed).to be(true) }

    context "when the charge was last edited before the date" do
      let(:updated_at) { period_start - 1.second }

      it { expect(changed).to be(false) }
    end

    context "when the charge does not accept a target wallet" do
      let(:accepts_target_wallet) { false }

      it { expect(changed).to be(false) }
    end
  end

  describe "the classification" do
    it "serves only known charge models" do
      expect(Charge::CHARGE_MODELS.map(&:to_s)).to include(*described_class::SUPPORTED_CHARGE_MODELS)
    end

    it "serves only known aggregation types" do
      expect(BillableMetric::AGGREGATION_TYPES.keys.map(&:to_s)).to include(*described_class::SUPPORTED_AGGREGATION_TYPES)
    end

    it "excludes exactly these charge models" do
      excluded = Charge::CHARGE_MODELS.map(&:to_s) - described_class::SUPPORTED_CHARGE_MODELS

      expect(excluded).to match_array(%w[percentage custom])
    end

    it "excludes exactly these aggregation types" do
      excluded = BillableMetric::AGGREGATION_TYPES.keys.map(&:to_s) - described_class::SUPPORTED_AGGREGATION_TYPES

      expect(excluded).to match_array(%w[unique_count_agg weighted_sum_agg custom_agg])
    end
  end
end
