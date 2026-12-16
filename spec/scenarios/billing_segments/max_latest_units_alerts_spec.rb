# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Max and Latest units alerts across a cycle rate change", :premium do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog contract_alerts], webhook_url: "https://example.com/webhooks") }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
  let(:start) { Time.utc(2027, 1, 1) }
  let(:switch) { Time.utc(2027, 1, 16) }
  let(:contract) { create(:contract, organization:, customer:, started_at: start) }
  let(:metric) { create(:billable_metric, organization:, aggregation_type:, field_name: "value") }
  let(:product) { create(:product, organization:, billable_metric: metric) }
  let(:card) { create(:rate_card, organization:, product:, currency: "USD", billing_timing: :arrears) }
  let(:alert) { organization.contract_alerts.find_by!(code: "units") }

  include_context "with webhook tracking"

  around do |example|
    travel_to(start - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    create(:rate_card_rate, organization:, rate_card: card, code: "old", effective_from: start,
      rate_properties: {amount: "1"})
    create(:contract_rate_card, organization:, contract:, rate_card: card, billing_scope: "cycle",
      effective_date: start.to_date, billing_anchor_date: start.to_date)
    travel_to(start) do
      api_call do
        post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/alerts", {alert: {
          code: "units", alert_type: "usage_units",
          scope: [{type: "contract", product_code: product.code}],
          thresholds: [{code: "high", value: "15", notify_on: %w[triggered resolved]}]
        }})
      end
    end
    travel_to(start + 1.day) { record_event(10) }
    travel_to(start + 9.days) do
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/#{card.code}/rates", {rate: {
          code: "new", effective_from: switch.iso8601, billing_interval_unit: "month",
          rate_model: "standard", rate_properties: {amount: "2"}
        }})
      end
    end
  end

  %i[max_agg latest_agg].each do |type|
    context "with #{type}" do
      let(:aggregation_type) { type }

      it "does not cross a units threshold at the rate switch, but does on a real observation" do
        travel_to(switch - 1.second) { evaluate_activity }
        expect(alert.reload.previous_value).to eq(10)

        travel_to(switch) { evaluate_activity }
        expect(alert.reload.previous_value).to eq(10)
        expect(alert.all_triggered_alerts).to be_empty

        travel_to(switch + 1.day) do
          record_event(20)
          evaluate_activity
          triggered = alert.all_triggered_alerts.sole
          expect(triggered).to have_attributes(kind: "triggered", previous_value: 10, current_value: 20)
          expect(triggered.crossed_thresholds).to eq([{"code" => "high", "value" => "15.0", "recurring" => false}])
          expect(alert_notifications("alert.triggered").pluck(:lago_id, :current_value)).to eq([[triggered.id, "20.0"]])
        end
      end
    end
  end

  context "with decreasing Latest observations" do
    let(:aggregation_type) { :latest_agg }

    it "resolves below the threshold and re-arms when the observed value rises again" do
      travel_to(switch) { evaluate_activity }
      expect(alert.all_triggered_alerts).to be_empty

      travel_to(switch + 1.day) do
        record_event(20)
        evaluate_activity
        expect(alert.all_triggered_alerts.sole).to have_attributes(kind: "triggered", current_value: 20)
      end

      travel_to(switch + 2.days) do
        record_event(6)
        evaluate_activity
        resolved = alert.all_triggered_alerts.find_by!(kind: :resolved)
        expect(resolved).to have_attributes(previous_value: 20, current_value: 6, fully_resolved: true)
        expect(alert_notifications("alert.resolved").pluck(:lago_id, :current_value)).to eq([[resolved.id, "6.0"]])
      end

      travel_to(switch + 3.days) do
        record_event(25)
        evaluate_activity
        triggered = alert.all_triggered_alerts.where(kind: :triggered).order(:triggered_at)
        expect(triggered.pluck(:previous_value, :current_value)).to eq([[10, 20], [6, 25]])
        expect(alert_notifications("alert.triggered").pluck(:lago_id, :current_value)).to eq([
          [triggered.first.id, "20.0"], [triggered.last.id, "25.0"]
        ])
      end
    end
  end

  def record_event(value)
    create_event({code: metric.code, external_contract_id: contract.external_id, timestamp: Time.current.to_i, properties: {value:}})
  end

  def evaluate_activity
    activity = UsageMonitoring::ContractActivity.find_by(contract:) || create(:contract_activity, organization:, contract:)
    UsageMonitoring::ProcessContractActivityJob.perform_now(activity.id)
    perform_all_enqueued_jobs
  end

  def alert_notifications(type)
    key = (type == "alert.resolved") ? :resolved_alert : :triggered_alert
    webhooks_sent.select { |webhook| webhook[:webhook_type] == type }.map { |webhook| webhook.fetch(key) }
  end
end
