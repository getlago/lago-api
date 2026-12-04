# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::Alert do
  let(:alert) { create(:alert, code: "my-code", thresholds: [10, 30, 50], recurring_threshold: 100) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:customer) { create_default(:customer) }

  describe "enums" do
    it do
      expect(subject).to define_enum_for(:direction)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(increasing: "increasing", decreasing: "decreasing")
    end
  end

  describe "associations" do
    it do
      expect(subject).to belong_to(:organization)
      expect(subject).to belong_to(:billable_metric).optional
      expect(subject).to belong_to(:wallet).optional
      expect(subject).to have_many(:thresholds).class_name("UsageMonitoring::AlertThreshold")
        .with_foreign_key(:usage_monitoring_alert_id).dependent(:delete_all).inverse_of(:alert)
      expect(subject).to have_many(:triggered_alerts).class_name("UsageMonitoring::TriggeredAlert")
        .with_foreign_key(:usage_monitoring_alert_id).conditions(kind: "triggered")
      expect(subject).to have_many(:all_triggered_alerts).class_name("UsageMonitoring::TriggeredAlert")
        .with_foreign_key(:usage_monitoring_alert_id).inverse_of(:alert)
    end
  end

  it { expect(described_class).to be_soft_deletable }

  it "stores the alert type in the inheritance column" do
    expect(described_class.inheritance_column).to eq("alert_type")
    expect(described_class.find(alert.id)).to be_a(UsageMonitoring::CurrentUsageAmountAlert)
  end

  describe "validations" do
    it do
      expect(subject).to validate_presence_of(:code)
      expect(subject).to validate_inclusion_of(:alert_type).in_array(described_class::STI_MAPPING.keys)
    end

    context "when type requires billable_metric_id" do
      it do
        alert = build(:billable_metric_current_usage_amount_alert, billable_metric_id: nil)
        expect(alert).to be_invalid
        expect(alert.errors[:billable_metric]).to eq ["value_is_mandatory"]
      end
    end

    context "when type requires wallet_id" do
      it do
        alert = build(:wallet_balance_amount_alert, wallet_id: nil)
        expect(alert).to be_invalid
        expect(alert.errors[:wallet]).to eq ["value_is_mandatory"]
      end
    end

    context "when billable_metric is set on a wallet alert" do
      it "is invalid" do
        wallet = create(:wallet)
        billable_metric = create(:billable_metric, organization: wallet.organization)
        alert = build(:wallet_balance_amount_alert, wallet:, billable_metric:)
        expect(alert).to be_invalid
        expect(alert.errors[:billable_metric]).to eq(["value_must_be_blank"])
      end
    end

    context "when code is not unique for a subscription" do
      it "raises an error" do
        expect {
          create(:billable_metric_current_usage_amount_alert, code: "my-code", subscription_external_id: alert.subscription_external_id, organization: alert.organization)
        }.to raise_error(ActiveRecord::RecordNotUnique)
      end
    end
  end

  describe ".find_sti_class" do
    it "returns correct constant for known alert types" do
      expect(described_class.find_sti_class("current_usage_amount")).to eq(UsageMonitoring::CurrentUsageAmountAlert)
      expect(described_class.find_sti_class("billable_metric_current_usage_amount")).to eq(UsageMonitoring::BillableMetricCurrentUsageAmountAlert)
      expect(described_class.find_sti_class("wallet_balance_amount")).to eq(UsageMonitoring::WalletBalanceAmountAlert)
      expect(described_class.find_sti_class("wallet_credits_balance")).to eq(UsageMonitoring::WalletCreditsBalanceAlert)
      expect(described_class.find_sti_class("wallet_ongoing_balance_amount")).to eq(UsageMonitoring::WalletOngoingBalanceAmountAlert)
      expect(described_class.find_sti_class("wallet_credits_ongoing_balance")).to eq(UsageMonitoring::WalletCreditsOngoingBalanceAlert)
    end

    it "raises KeyError for unknown alert type" do
      expect { described_class.find_sti_class("unknown_type") }.to raise_error(KeyError)
    end
  end

  describe ".sti_name" do
    it "returns correct sti_name for subclasses" do
      stub_const("UsageMonitoring::CurrentUsageAmountAlert", Class.new(described_class))
      stub_const("UsageMonitoring::BillableMetricCurrentUsageAmountAlert", Class.new(described_class))

      expect(UsageMonitoring::CurrentUsageAmountAlert.sti_name).to eq("current_usage_amount")
      expect(UsageMonitoring::BillableMetricCurrentUsageAmountAlert.sti_name).to eq("billable_metric_current_usage_amount")
    end
  end

  describe "#one_time_thresholds_values" do
    it "returns sorted unique threshold values" do
      expect(alert.one_time_thresholds_values).to eq([10, 30, 50])
    end
  end

  describe "#find_thresholds_crossed" do
    context "when alert has only recurring thresholds (no one-time thresholds)" do
      let(:alert) { create(:alert, code: "only-recurring", thresholds: nil, recurring_threshold: 100) }

      it "does not raise ArgumentError for increasing direction" do
        alert.previous_value = 0
        expect(alert.find_thresholds_crossed(150)).to eq([100])
      end

      it "does not raise ArgumentError for decreasing direction" do
        alert.direction = "decreasing"
        alert.previous_value = 50
        expect(alert.find_thresholds_crossed(-150)).to eq([-100])
      end
    end

    context "when direction is increasing" do
      it "returns threshold values between previous_value and current (inclusive)" do
        alert.previous_value = 8
        expect(alert.find_thresholds_crossed(8)).to eq([]) # exclude previous_values
        expect(alert.find_thresholds_crossed(30)).to eq([10, 30])
        alert.previous_value = 31
        expect(alert.find_thresholds_crossed(60)).to eq([50])
      end

      it "returns empty array if no thresholds crossed" do
        alert.previous_value = 30
        expect(alert.find_thresholds_crossed(29)).to be_empty
      end

      it "returns recurring threshold if crossed" do
        alert.previous_value = 33
        expect(alert.find_thresholds_crossed(351)).to eq([50, 150, 250, 350])
      end

      it "does not return again a recurring threshold equal to previous_value" do
        alert.previous_value = 150
        expect(alert.find_thresholds_crossed(260)).to eq([250])
      end

      it "returns one-time and recurring thresholds crossed together" do
        alert.previous_value = 20
        expect(alert.find_thresholds_crossed(150)).to eq([30, 50, 150])
        alert.previous_value = 50
        expect(alert.find_thresholds_crossed(150)).to eq([150])
        alert.previous_value = 30
        expect(alert.find_thresholds_crossed(50)).to eq([50])
        alert.previous_value = 0
        expect(alert.find_thresholds_crossed(10)).to eq([10])
      end
    end

    context "when direction is decreasing" do
      let(:alert) { create(:alert, code: "my-code", thresholds: [200, 500, 800], recurring_threshold: 100, direction: "decreasing") }

      it "returns threshold values between current and previous_value (inclusive)" do
        alert.previous_value = 1000
        expect(alert.find_thresholds_crossed(1000)).to eq([]) # exclude previous_values
        expect(alert.find_thresholds_crossed(500)).to eq([500, 800])
        alert.previous_value = 450
        expect(alert.find_thresholds_crossed(100)).to eq([100, 200])
      end

      it "returns empty array if value increases" do
        alert.previous_value = 400
        expect(alert.find_thresholds_crossed(450)).to be_empty
      end

      it "returns empty array if no thresholds crossed" do
        alert.previous_value = 700
        expect(alert.find_thresholds_crossed(600)).to be_empty
      end

      it "returns recurring thresholds if crossed" do
        alert.previous_value = 600
        expect(alert.find_thresholds_crossed(-100)).to eq([-100, 0, 100, 200, 500])
      end

      it "does not return again a recurring threshold equal to previous_value" do
        alert.previous_value = 100
        expect(alert.find_thresholds_crossed(-50)).to eq([0])
      end

      it "returns one-time and recurring thresholds crossed together" do
        alert.previous_value = 900
        expect(alert.find_thresholds_crossed(100)).to eq([100, 200, 500, 800])
        alert.previous_value = 200
        expect(alert.find_thresholds_crossed(0)).to eq([0, 100])
        alert.previous_value = 500
        expect(alert.find_thresholds_crossed(200)).to eq([200])
        alert.previous_value = 50
        expect(alert.find_thresholds_crossed(0)).to eq([0])
      end
    end

    context "when previous is given" do
      it "crosses from it instead of the stored previous_value, which it leaves unchanged" do
        alert.previous_value = 150
        # one-time 10, 30, 50, then recurring lines every 100 past the last one-time line: 50 + 100 = 150
        expect(alert.find_thresholds_crossed(150, previous: 0)).to eq([10, 30, 50, 150])
        expect(alert.previous_value).to eq(150)
      end

      it "crosses from it when direction is decreasing" do
        alert.direction = "decreasing"
        alert.previous_value = -150
        # one-time 50, 30, 10 below 60, then recurring lines every 100 below the first one-time line: 10 - 100 = -90
        expect(alert.find_thresholds_crossed(-150, previous: 60)).to eq([-90, 10, 30, 50])
        expect(alert.previous_value).to eq(-150)
      end
    end
  end

  describe "#formatted_crossed_thresholds" do
    it "returns formatted array of crossed thresholds matching given values" do
      result = alert.formatted_crossed_thresholds([10, 30])
      expect(result).to contain_exactly(
        {code: "warn10", value: 10, recurring: false},
        {code: "warn30", value: 30, recurring: false}
      )
    end

    context "when there is a non-recurring and a recurring threshold with the same value" do
      let(:alert) { create(:alert, code: "my-code", thresholds: [10, 15, 50], recurring_threshold: 10) }

      it "rejects the recurring threshold" do
        expect(alert.formatted_crossed_thresholds([10, 15])).to eq([
          {code: "warn10", recurring: false, value: 10},
          {code: "warn15", recurring: false, value: 15}
        ])
      end
    end

    context "when crossed thresholds isn't part of threshold values" do
      it "assumes it's recurring" do
        expect(alert.formatted_crossed_thresholds([40, 41, 42])).to eq([
          {code: "rec", recurring: true, value: 40},
          {code: "rec", recurring: true, value: 41},
          {code: "rec", recurring: true, value: 42}
        ])
      end
    end
  end

  describe "#find_value" do
    it "raises NotImplementedError" do
      expect { alert.find_value(double) }.to raise_error(NotImplementedError)
    end
  end

  describe "#find_thresholds_recovered" do
    context "when the alert is increasing" do
      let(:alert) { create(:alert, code: "rec-up", thresholds: [10, 30, 50], previous_value:) }
      let(:previous_value) { 55 }

      it "returns the lines left behind on the way down" do
        expect(alert.find_thresholds_recovered(20)).to eq([30, 50])
      end

      it "keeps a line in alarm when the value lands exactly on it" do
        expect(alert.find_thresholds_recovered(30)).to eq([50])
      end

      context "when the value did not fall" do
        let(:previous_value) { 20 }

        it "returns nothing" do
          expect(alert.find_thresholds_recovered(25)).to eq([])
        end
      end

      context "with a recurring threshold" do
        let(:alert) { create(:alert, code: "rec-up", thresholds: [10, 30, 50], recurring_threshold: 20, previous_value:) }

        it "ignores recurring lines" do
          expect(alert.find_thresholds_recovered(5)).to eq([10, 30, 50])
        end
      end
    end

    context "when the alert is decreasing" do
      let(:alert) { create(:wallet_balance_amount_alert, code: "rec-down", thresholds: [100, 500], previous_value:) }
      let(:previous_value) { 0 }

      it "returns the lines left behind on the way up" do
        expect(alert.find_thresholds_recovered(600)).to eq([100, 500])
      end

      it "keeps a line in alarm when the balance lands exactly on it" do
        expect(alert.find_thresholds_recovered(500)).to eq([100])
      end

      context "when the balance did not rise" do
        let(:previous_value) { 600 }

        it "returns nothing" do
          expect(alert.find_thresholds_recovered(550)).to eq([])
        end
      end
    end
  end

  describe "#in_alarm?" do
    context "when the alert is increasing" do
      let(:alert) { create(:alert, code: "alarm-up", thresholds: [10]) }

      it "is in alarm once the value reaches the line" do
        expect(alert.in_alarm?(10, 10)).to be true
        expect(alert.in_alarm?(10, 11)).to be true
        expect(alert.in_alarm?(10, 9)).to be false
      end
    end

    context "when the alert is decreasing" do
      let(:alert) { create(:wallet_balance_amount_alert, code: "alarm-down", thresholds: [100]) }

      it "is in alarm once the balance reaches the line" do
        expect(alert.in_alarm?(100, 100)).to be true
        expect(alert.in_alarm?(100, 99)).to be true
        expect(alert.in_alarm?(100, 101)).to be false
      end
    end
  end

  describe "#fully_resolved?" do
    let(:alert) { create(:alert, code: "clear", thresholds: [10, 30]) }

    it "is false while any line is still crossed, opted in or not" do
      expect(alert.fully_resolved?(15)).to be false
    end

    it "is true only once every line is clear" do
      expect(alert.fully_resolved?(5)).to be true
    end

    context "with a recurring threshold" do
      let(:alert) { create(:alert, code: "clear-recurring", thresholds: [10], recurring_threshold: 5) }

      it "measures the recurring step from the last one-time threshold, not from zero" do
        expect(alert.fully_resolved?(7)).to be true
        expect(alert.fully_resolved?(15)).to be false
      end
    end

    context "when the alert is decreasing" do
      let(:alert) { create(:wallet_balance_amount_alert, code: "clear-down", thresholds: [100], recurring_threshold: 30) }

      it "measures the recurring step down from the first one-time threshold" do
        expect(alert.fully_resolved?(120)).to be true
        expect(alert.fully_resolved?(70)).to be false
      end
    end
  end

  describe "#in_alarm_line_labels" do
    let(:alert) { create(:alert, code: "labels", thresholds: nil, recurring_threshold: 50) }

    before do
      create(:alert_threshold, alert:, organization: alert.organization, code: "warn", value: 10)
      create(:alert_threshold, alert:, organization: alert.organization, code: nil, value: 20)
      alert.reload_thresholds
    end

    it "names every line still in alarm by its code, or by its value without one" do
      expect(alert.in_alarm_line_labels(25)).to eq(["warn", "20.0"])
    end

    it "includes the first recurring line" do
      expect(alert.in_alarm_line_labels(75)).to eq(["warn", "20.0", alert.recurring_threshold.code])
    end

    it "is empty once every line is clear" do
      expect(alert.in_alarm_line_labels(5)).to eq([])
    end
  end

  describe "#reload_thresholds" do
    let(:alert) { create(:alert, code: "reload", thresholds: [10]) }

    it "forgets the thresholds read before they were replaced" do
      expect(alert.one_time_thresholds_values).to eq([10])

      alert.thresholds.delete_all
      alert.thresholds.create!(organization: alert.organization, value: 40)
      alert.reload_thresholds

      expect(alert.one_time_thresholds_values).to eq([40])
    end
  end

  describe "#window_resets_each_period?" do
    let(:subscription) { create(:subscription) }

    it "is false for alerts whose value never restarts with the billing period" do
      expect(create(:lifetime_usage_amount_alert).window_resets_each_period?(subscription)).to be false
      expect(create(:wallet_balance_amount_alert).window_resets_each_period?(nil)).to be false
    end
  end

  describe "#watches_wallet?" do
    it "is true for the alerts evaluated on a wallet" do
      expect(build_stubbed(:wallet_balance_amount_alert).watches_wallet?).to be(true)
      expect(build_stubbed(:wallet_credits_balance_alert).watches_wallet?).to be(true)
      expect(build_stubbed(:wallet_ongoing_balance_amount_alert).watches_wallet?).to be(true)
      expect(build_stubbed(:wallet_credits_ongoing_balance_alert).watches_wallet?).to be(true)
    end

    it "is false for the alerts evaluated on usage" do
      expect(build_stubbed(:usage_current_amount_alert, subscription_external_id: "sub").watches_wallet?).to be(false)
      expect(build_stubbed(:lifetime_usage_amount_alert, subscription_external_id: "sub").watches_wallet?).to be(false)
      expect(build_stubbed(:billable_metric_current_usage_amount_alert, subscription_external_id: "sub").watches_wallet?).to be(false)
      expect(build_stubbed(:billable_metric_current_usage_units_alert, subscription_external_id: "sub").watches_wallet?).to be(false)
      expect(build_stubbed(:billable_metric_lifetime_usage_units_alert, subscription_external_id: "sub").watches_wallet?).to be(false)
    end
  end
end
