# frozen_string_literal: true

require "rails_helper"

RSpec.describe UsageMonitoring::ProcessSubscriptionActivityService, :premium do
  subject(:service) { described_class.new(subscription_activity:) }

  let(:organization) { create_default(:organization, premium_integrations:) }
  let(:mocked_current_usage) { double("current_usage") } # rubocop:disable RSpec/VerifiedDoubles
  let(:customer) { create_default(:customer, organization:) }
  let(:subscription) { create_default(:subscription, customer:) }
  let(:subscription_activity) { create(:subscription_activity, subscription:, organization:) }

  before do
    subscription_activity
    allow(::Invoices::CustomerUsageService).to receive(:call)
      .and_return(Invoices::CustomerUsageService::Result.new.tap { it.usage = mocked_current_usage })
    allow(LifetimeUsages::CalculateService).to receive(:call!)
    allow(LifetimeUsages::CheckThresholdsService).to receive(:call!)
  end

  context "when the organization was deactivated after the activity was enqueued" do
    include_context "with self-serve enabled"

    let(:organization) { create_default(:organization, :deactivated) }
    let(:subscription_activity) { create(:subscription_activity, subscription:, organization:, enqueued: true, enqueued_at: Time.current) }

    it "computes nothing and leaves the activity to the sweep" do
      expect(service.call).to be_success

      expect(::Invoices::CustomerUsageService).not_to have_received(:call)
      expect(subscription_activity.reload).to have_attributes(enqueued: false, enqueued_at: nil)
    end
  end

  context "when both lifetime_usage and progressive_billing are enabled" do
    let(:premium_integrations) { %w[lifetime_usage progressive_billing] }

    it "calls both services and deletes subscription_activity" do
      result = service.call

      expect(LifetimeUsages::CalculateService).to have_received(:call!).with(
        lifetime_usage: subscription.lifetime_usage || an_instance_of(LifetimeUsage),
        current_usage: mocked_current_usage
      )
      expect(LifetimeUsages::CheckThresholdsService).to have_received(:call!).with(
        lifetime_usage: subscription.lifetime_usage || an_instance_of(LifetimeUsage)
      )

      expect(result).to be_success
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  context "when lifetime_usage and progressive_billing are both disabled" do
    let(:premium_integrations) { ["salesforce"] }

    it "calculates and checks thresholds are not called" do
      result = service.call

      expect(LifetimeUsages::CalculateService).not_to have_received(:call!)
      expect(LifetimeUsages::CheckThresholdsService).not_to have_received(:call!)

      expect(result).to be_success
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound) # deleted
    end

    it "creates a lifetime usage if does not exist" do
      subscription.lifetime_usage&.delete
      expect { service.call }.to change { subscription.reload.lifetime_usage.present? }.from(false).to(true)
    end
  end

  context "when only using lifetime_usage" do
    let(:premium_integrations) { ["lifetime_usage"] }

    it "calls calculate service and deletes subscription_activity" do
      result = service.call

      expect(LifetimeUsages::CalculateService).to have_received(:call!).with(
        lifetime_usage: subscription.lifetime_usage || an_instance_of(LifetimeUsage),
        current_usage: mocked_current_usage
      )
      expect(LifetimeUsages::CheckThresholdsService).not_to have_received(:call!)

      expect(result).to be_success
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  context "when progressive_billing_enabled is true" do
    let(:premium_integrations) { ["progressive_billing"] }

    it "calls both calculate and check thresholds services and deletes subscription_activity" do
      result = service.call

      expect(LifetimeUsages::CalculateService).to have_received(:call!).with(
        lifetime_usage: subscription.lifetime_usage || an_instance_of(LifetimeUsage),
        current_usage: mocked_current_usage
      )
      expect(LifetimeUsages::CheckThresholdsService).to have_received(:call!).with(
        lifetime_usage: subscription.lifetime_usage || an_instance_of(LifetimeUsage)
      )

      expect(result).to be_success
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  context "when lifetime_usage already exists" do
    let(:premium_integrations) { %w[progressive_billing] }

    it "does not create a new lifetime usage" do
      create(:lifetime_usage, subscription: subscription, organization: organization)
      expect { service.call }.not_to change(LifetimeUsage, :count)
    end
  end

  context "when subscription has alerts" do
    let(:premium_integrations) { [] }
    let(:billable_metric) { create(:billable_metric, organization:) }
    let(:alert) { create(:usage_current_amount_alert, organization:, subscription_external_id: subscription.external_id) }
    let(:alert_2) { create(:billable_metric_current_usage_amount_alert, billable_metric:, organization:, subscription_external_id: subscription.external_id) }
    let(:alert_3) { create(:billable_metric_current_usage_units_alert, billable_metric:, organization:, subscription_external_id: subscription.external_id) }
    let(:alert_4) { create(:lifetime_usage_amount_alert, organization:, subscription_external_id: subscription.external_id) }

    before do
      freeze_time
      alert
      alert_2
      alert_3
      alert_4
      allow(::UsageMonitoring::ProcessAlertService).to receive(:call)
    end

    it "processes the alerts" do
      service.call
      expect(::UsageMonitoring::ProcessAlertService).to have_received(:call).exactly(4).times
      expect(::UsageMonitoring::ProcessAlertService).to have_received(:call).with(alert: alert, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
      expect(::UsageMonitoring::ProcessAlertService).to have_received(:call).with(alert: alert_2, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
      expect(::UsageMonitoring::ProcessAlertService).to have_received(:call).with(alert: alert_3, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
      expect(::UsageMonitoring::ProcessAlertService).to have_received(:call).with(alert: alert_4, alertable: subscription, current_metrics: subscription.lifetime_usage)
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end

    context "when progressive billing already computed the usage" do
      let(:premium_integrations) { %w[progressive_billing] }

      it "computes the current usage once for progressive billing and the alerts" do
        service.call

        expect(::Invoices::CustomerUsageService).to have_received(:call).once.with(
          customer:,
          subscription:,
          apply_taxes: false,
          with_cache: true,
          use_usage_buckets: true
        )
        expect(::UsageMonitoring::ProcessAlertService).to have_received(:call)
          .with(alert:, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
      end

      it "dates the alerts with the time read before progressive billing built the usage" do
        measured_at = Time.current
        allow(::Invoices::CustomerUsageService).to receive(:call) do
          travel 2.seconds
          Invoices::CustomerUsageService::Result.new.tap { it.usage = mocked_current_usage }
        end

        service.call

        expect(::UsageMonitoring::ProcessAlertService).to have_received(:call)
          .with(alert:, alertable: subscription, current_metrics: mocked_current_usage, measured_at:, expected_billable_metric_id: nil)
      end
    end

    context "when progressive billing could not build the usage" do
      let(:premium_integrations) { %w[progressive_billing] }

      before do
        allow(::Invoices::CustomerUsageService).to receive(:call)
          .and_return(Invoices::CustomerUsageService::Result.new.service_failure!(code: "usage_failure", message: "unreachable"))
        allow(::UsageMonitoring::EvaluateSubscriptionUsageAlertsService).to receive(:call)
      end

      it "lets the alerts build their own usage" do
        service.call

        expect(::UsageMonitoring::EvaluateSubscriptionUsageAlertsService).to have_received(:call)
          .with(hash_including(full_plan_usage: nil))
      end
    end

    context "when alerting fail" do
      it "deletes subscription_activity before raising" do
        allow(::UsageMonitoring::ProcessAlertService).to receive(:call).and_raise(StandardError, "boom")
        expect { service.call }.to raise_error(StandardError, "boom")
        expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
      end
    end

    context "when one alert fails" do
      it "still processes the other alerts and raises the first error" do
        allow(::UsageMonitoring::ProcessAlertService).to receive(:call).and_call_original
        allow(::UsageMonitoring::ProcessAlertService).to receive(:call)
          .with(alert: alert, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
          .and_raise(StandardError, "first alert failed")
        allow(::UsageMonitoring::ProcessAlertService).to receive(:call)
          .with(alert: alert_2, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
        allow(::UsageMonitoring::ProcessAlertService).to receive(:call)
          .with(alert: alert_3, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
        allow(::UsageMonitoring::ProcessAlertService).to receive(:call)
          .with(alert: alert_4, alertable: subscription, current_metrics: subscription.lifetime_usage)

        expect { service.call }.to raise_error(StandardError, "first alert failed")

        expect(::UsageMonitoring::ProcessAlertService).to have_received(:call)
          .with(alert: alert_2, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
        expect(::UsageMonitoring::ProcessAlertService).to have_received(:call)
          .with(alert: alert_3, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
        expect(::UsageMonitoring::ProcessAlertService).to have_received(:call)
          .with(alert: alert_4, alertable: subscription, current_metrics: subscription.lifetime_usage)
        expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
      end
    end

    context "when progressive_billing fail" do
      let(:premium_integrations) { %w[lifetime_usage progressive_billing] }

      it "processes alert and then raise" do
        allow(LifetimeUsages::CheckThresholdsService).to receive(:call!).and_raise(StandardError, "boom")
        expect { service.call }.to raise_error(StandardError, "boom")
        expect(::UsageMonitoring::ProcessAlertService).to have_received(:call).with(alert:, alertable: subscription, current_metrics: mocked_current_usage, measured_at: Time.current, expected_billable_metric_id: nil)
        expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
      end
    end
  end

  context "when subscription has billable_metric_lifetime_usage_units alert" do
    let(:premium_integrations) { [] }
    let(:billable_metric) { create(:billable_metric, organization:) }
    let(:charge) { create(:standard_charge, billable_metric:, plan: subscription.plan) }
    let(:alert_5) do
      create(:billable_metric_lifetime_usage_units_alert,
        billable_metric:, organization:, subscription_external_id: subscription.external_id)
    end

    before do
      charge
      alert_5
    end

    it "enqueues ProcessLifetimeUsageAlertJob with the default processing interval delay" do
      freeze_time do
        service.call

        expect(UsageMonitoring::ProcessLifetimeUsageAlertJob)
          .to have_been_enqueued.with(alert: alert_5, subscription:).at(1.minute.from_now)
      end
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end

    context "when LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS is set" do
      before { ENV["LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS"] = "30" }
      after { ENV.delete("LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS") }

      it "enqueues ProcessLifetimeUsageAlertJob with the configured delay" do
        freeze_time do
          service.call

          expect(UsageMonitoring::ProcessLifetimeUsageAlertJob)
            .to have_been_enqueued.with(alert: alert_5, subscription:).at(30.seconds.from_now)
        end
      end
    end

    context "when the job enqueue raises" do
      before do
        allow(queue_adapter).to receive(:enqueue_at).and_raise(StandardError, "enqueue failed")
      end

      it "deletes subscription_activity before raising" do
        expect { service.call }.to raise_error(StandardError, "enqueue failed")
        expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
      end
    end
  end

  context "when the subscription is no longer active" do
    let(:premium_integrations) { ["lifetime_usage"] }
    let(:alert) { create(:alert, organization:, subscription_external_id: subscription.external_id, thresholds: [10]) }

    before do
      alert
      allow(UsageMonitoring::ProcessAlertService).to receive(:call)
      subscription.mark_as_terminated!
    end

    it "does not evaluate alerts and drops the stale activity" do
      service.call

      expect(UsageMonitoring::ProcessAlertService).not_to have_received(:call)
      expect(::Invoices::CustomerUsageService).not_to have_received(:call)
      expect { subscription_activity.reload }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
