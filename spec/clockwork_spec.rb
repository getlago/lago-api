# frozen_string_literal: true

require "rails_helper"

describe Clockwork do
  after { Clockwork::Test.clear! }

  let(:clock_file) { Rails.root.join("clock.rb") }

  describe "schedule:terminate_expired_wallet_transaction_rules" do
    let(:job) { "schedule:terminate_expired_wallet_transaction_rules" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:50:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:50:00") }

    it "enqueues a terminate expired wallet transaction rules job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::TerminateRecurringTransactionRulesJob).to have_been_enqueued
    end
  end

  describe "schedule:purge_organizations" do
    let(:job) { "schedule:purge_organizations" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:01:00") }

    it "enqueues a purge organizations job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::PurgeOrganizationsJob).to have_been_enqueued
    end
  end

  describe "schedule:bill_customers" do
    let(:job) { "schedule:bill_customers" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:01:00") }

    it "enqueue a subscription biller job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::SubscriptionsBillerJob).to have_been_enqueued
    end

    context "when periodic billing is disabled" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_DISABLE_PERIODIC_BILLING").and_return("true")
      end

      it "does not run the job" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end
  end

  describe "schedule:activate_subscriptions" do
    let(:job) { "schedule:activate_subscriptions" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    it "enqueue a activate subscriptions job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::ActivateSubscriptionsJob).to have_been_enqueued
    end
  end

  describe "schedule:activate_contracts" do
    let(:job) { "schedule:activate_contracts" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    it "enqueues an activate contracts job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::ActivateContractsJob).to have_been_enqueued
    end
  end

  describe "schedule:terminate_ended_contracts" do
    let(:job) { "schedule:terminate_ended_contracts" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    it "enqueues a terminate ended contracts job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::TerminateEndedContractsJob).to have_been_enqueued
    end
  end

  describe "schedule:process_subscription_activity" do
    let(:job) { "schedule:process_subscription_activity" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    it "enqueue a process subscription activity job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(30)

      Clockwork::Test.block_for(job).call
      expect(Clock::ProcessAllSubscriptionActivitiesJob).to have_been_enqueued.once
    end

    context "with a custom refresh interval configured" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS").and_return("150")
      end

      it 'uses the ENV["LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(12)

        Clockwork::Test.block_for(job).call
        expect(Clock::ProcessAllSubscriptionActivitiesJob).to have_been_enqueued.once

        expect(ENV).to have_received(:[]).with("LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS")
      end
    end
  end

  describe "schedule:process_contract_activity" do
    let(:job) { "schedule:process_contract_activity" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    it "enqueues a process contract activities job every minute" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(30)

      Clockwork::Test.block_for(job).call
      expect(Clock::ProcessAllContractActivitiesJob).to have_been_enqueued.once
    end

    context "with a custom interval configured" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS").and_return("150")
      end

      it 'uses the interval of the subscription activities, ENV["LAGO_SUBSCRIPTION_ACTIVITY_PROCESSING_INTERVAL_SECONDS"]' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(12)

        Clockwork::Test.block_for(job).call
        expect(Clock::ProcessAllContractActivitiesJob).to have_been_enqueued.once
      end
    end
  end

  describe "schedule:post_validate_events" do
    let(:job) { "schedule:post_validate_events" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 01:00:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 03:00:00") }

    it "enqueue a activate subscriptions job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(2)

      Clockwork::Test.block_for(job).call
      expect(Clock::EventsValidationJob).to have_been_enqueued
    end
  end

  describe "schedule:refresh_lifetime_usages" do
    let(:job) { "schedule:refresh_lifetime_usages" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    it "enqueue a refresh lifetime usages job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::RefreshLifetimeUsagesJob).to have_been_enqueued
    end

    context "with a custom refresh interval configured" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_LIFETIME_USAGE_REFRESH_INTERVAL_SECONDS").and_return("150")
      end

      it 'uses the ENV["LAGO_LIFETIME_USAGE_REFRESH_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(12)

        Clockwork::Test.block_for(job).call
        expect(Clock::RefreshLifetimeUsagesJob).to have_been_enqueued

        expect(ENV).to have_received(:[]).with("LAGO_LIFETIME_USAGE_REFRESH_INTERVAL_SECONDS")
      end
    end
  end

  describe "schedule:retry_generating_subscription_invoices" do
    let(:job) { "schedule:retry_generating_subscription_invoices" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:01:00") }

    it "enqueues a Clock::RetryGeneratingSubscriptionInvoiceJob" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::RetryGeneratingSubscriptionInvoicesJob).to have_been_enqueued
    end
  end

  describe "schedule:bill_terminated_subscriptions" do
    let(:job) { "schedule:bill_terminated_subscriptions" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:01:00") }

    it "enqueues a Clock::BillTerminatedSubscriptionsJob" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::BillTerminatedSubscriptionsJob).to have_been_enqueued
    end
  end

  describe "schedule:compute_daily_usage" do
    let(:job) { "schedule:compute_daily_usage" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:01:00") }

    it "enqueue a activate subscriptions job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::ComputeAllDailyUsagesJob).to have_been_enqueued
    end
  end

  describe "schedule:process_dunning_campaigns" do
    let(:job) { "schedule:process_dunning_campaigns" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:01:00") }

    it "enqueue a process dunning campaigns job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::ProcessDunningCampaignsJob).to have_been_enqueued
    end
  end

  describe "schedule:expire_order_forms" do
    let(:job) { "schedule:expire_order_forms" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:30:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:30:00") }

    it "enqueues an expire order forms job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::ExpireOrderFormsJob).to have_been_enqueued
    end
  end

  describe "schedule:terminate_organizations_billing" do
    let(:job) { "schedule:terminate_organizations_billing" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:00:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:00:00") }

    it "enqueues a terminate organizations billing job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::TerminateOrganizationsBillingJob).to have_been_enqueued
    end
  end

  describe "schedule:execute_scheduled_orders" do
    let(:job) { "schedule:execute_scheduled_orders" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:30:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:30:00") }

    it "enqueues an execute scheduled orders job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::ExecuteScheduledOrdersJob).to have_been_enqueued
    end
  end

  describe "schedule:clean_inbound_webhooks" do
    let(:job) { "schedule:clean_inbound_webhooks" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("2 Apr 2022 00:00:00") }

    it "enqueue a clean inbound webhooks job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::InboundWebhooksCleanupJob).to have_been_enqueued
    end
  end

  describe "schedule:clean_record_deletions" do
    let(:job) { "schedule:clean_record_deletions" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("2 Apr 2022 00:00:00") }

    it "enqueue a clean record deletions job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::RecordDeletionsCleanupJob).to have_been_enqueued
    end
  end

  describe "schedule:clean_x402_sign_in_nonces" do
    let(:job) { "schedule:clean_x402_sign_in_nonces" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("2 Apr 2022 00:00:00") }

    it "enqueue a clean x402 sign-in nonces job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::X402SignInNoncesCleanupJob).to have_been_enqueued
    end
  end

  describe "schedule:clean_finance_exports" do
    let(:job) { "schedule:clean_finance_exports" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("2 Apr 2022 00:00:00") }

    it "enqueues a clean finance exports job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::FinanceExportsCleanupJob).to have_been_enqueued
    end
  end

  describe "schedule:clean_pending_signups" do
    let(:job) { "schedule:clean_pending_signups" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("2 Apr 2022 00:00:00") }

    it "enqueues a clean pending signups job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::PendingSignupsCleanupJob).to have_been_enqueued
    end
  end

  describe "schedule:retry_pending_vies_checks" do
    let(:job) { "schedule:retry_pending_vies_checks" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:05:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:05:00") }

    it "enqueues a retry pending VIES checks job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::RetryPendingViesChecksJob).to have_been_enqueued
    end
  end

  describe "schedule:retry_inbound_webhooks" do
    let(:job) { "schedule:retry_inbound_webhooks" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:05:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:20:00") }

    it "enqueue a retry inbound webhooks job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.minute
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::InboundWebhooksRetryJob).to have_been_enqueued
    end
  end

  describe "schedule:reconcile_x402_settlements" do
    let(:job) { "schedule:reconcile_x402_settlements" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:00:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:05:00") }

    it "enqueues a reconcile x402 settlements job every minute" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(5)

      Clockwork::Test.block_for(job).call
      expect(Clock::ReconcileX402SettlementsJob).to have_been_enqueued
    end
  end

  describe "schedule:refresh_flagged_subscriptions" do
    let(:job) { "schedule:refresh_flagged_subscriptions" }
    let(:start_time) { Time.zone.parse("2025-03-27T00:05:00") }
    let(:end_time) { Time.zone.parse("2025-03-27T00:06:00") }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("LAGO_KAFKA_BOOTSTRAP_SERVERS").and_return("redpanda:9092")
      allow(ENV).to receive(:[]).with("LAGO_REDIS_STORE_URL").and_return("redis:6379")
      allow(ENV).to receive(:[]).with("LAGO_CLICKHOUSE_ENABLED").and_return("true")
    end

    it "enqueue a refresh flagged subscriptions job every 10 seconds" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::ConsumeSubscriptionRefreshedQueueJob).to have_been_enqueued
    end
  end

  describe "schedule:refresh_flagged_contracts" do
    let(:job) { "schedule:refresh_flagged_contracts" }
    let(:start_time) { Time.zone.parse("2025-03-27T00:05:00") }
    let(:end_time) { Time.zone.parse("2025-03-27T00:06:00") }

    context "with the redis store and ClickHouse configured" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_REDIS_STORE_URL").and_return("redis:6379")
        allow(ENV).to receive(:[]).with("LAGO_CLICKHOUSE_ENABLED").and_return("true")
      end

      it "enqueues a refresh flagged contracts job every 10 seconds" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(6)

        Clockwork::Test.block_for(job).call
        expect(Clock::ConsumeContractRefreshedQueueJob).to have_been_enqueued.once
      end
    end

    context "without ClickHouse" do
      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_REDIS_STORE_URL").and_return("redis:6379")
        allow(ENV).to receive(:[]).with("LAGO_CLICKHOUSE_ENABLED").and_return(nil)
      end

      it "does not schedule the job" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end
  end

  describe "schedule:process_dedicated_orgs_subscription_activities" do
    let(:job) { "schedule:process_dedicated_orgs_subscription_activities" }
    let(:start_time) { Time.zone.parse("2025-03-27T00:05:00") }
    let(:end_time) { Time.zone.parse("2025-03-27T00:06:00") }

    before do
      allow(ENV).to receive(:[]).and_call_original
      stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", ["org-1"])
    end

    it "enqueues a process dedicated orgs subscription activities job every 5 seconds" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(12)

      Clockwork::Test.block_for(job).call
      expect(Clock::ProcessDedicatedOrgsSubscriptionActivitiesJob).to have_been_enqueued
    end

    context "with a custom interval configured" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_DEDICATED_REFRESH_INTERVAL_SECONDS").and_return("10")
      end

      it 'uses the ENV["LAGO_DEDICATED_REFRESH_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(6)

        Clockwork::Test.block_for(job).call
        expect(Clock::ProcessDedicatedOrgsSubscriptionActivitiesJob).to have_been_enqueued
      end
    end

    context "when the dedicated org list is empty" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", []) }

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end
  end

  describe "schedule:refresh_wallets_ongoing_balance" do
    let(:job) { "schedule:refresh_wallets_ongoing_balance" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("LAGO_REDIS_CACHE_URL").and_return("redis:6379")
      allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return(nil)
    end

    it "enqueue a refresh wallets ongoing balance job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::RefreshWalletsOngoingBalanceJob).to have_been_enqueued
    end

    context "with a custom refresh interval configured" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_WALLET_ONGOING_BALANCE_REFRESH_INTERVAL_SECONDS").and_return("150")
      end

      it 'uses the ENV["LAGO_WALLET_ONGOING_BALANCE_REFRESH_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(12)

        Clockwork::Test.block_for(job).call
        expect(Clock::RefreshWalletsOngoingBalanceJob).to have_been_enqueued

        expect(ENV).to have_received(:[]).with("LAGO_WALLET_ONGOING_BALANCE_REFRESH_INTERVAL_SECONDS")
      end
    end

    context "when wallet refresh is disabled" do
      before { allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return("true") }

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end
  end

  describe "schedule:refresh_dedicated_org_wallets" do
    let(:job) { "schedule:refresh_dedicated_org_wallets" }
    let(:start_time) { Time.zone.parse("2025-03-27T00:05:00") }
    let(:end_time) { Time.zone.parse("2025-03-27T00:06:00") }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("LAGO_REDIS_CACHE_URL").and_return("redis:6379")
      allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return(nil)
      stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", ["org-1"])
    end

    it "enqueue a refresh dedicated org wallets job every 5 seconds" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(12)

      Clockwork::Test.block_for(job).call
      expect(Clock::RefreshDedicatedOrgWalletsOngoingBalanceJob).to have_been_enqueued
    end

    context "with a custom interval configured" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_DEDICATED_REFRESH_INTERVAL_SECONDS").and_return("10")
      end

      it 'uses the ENV["LAGO_DEDICATED_REFRESH_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(6)

        Clockwork::Test.block_for(job).call
        expect(Clock::RefreshDedicatedOrgWalletsOngoingBalanceJob).to have_been_enqueued
      end
    end
  end

  describe "schedule:grant_credit_allocations" do
    let(:job) { "schedule:grant_credit_allocations" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:00:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:00:00") }

    it "enqueues a credit allocation grant job once an hour" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::GrantCreditAllocationsJob).to have_been_enqueued
    end
  end

  describe "schedule:refresh_contract_wallets_ongoing_balance" do
    let(:job) { "schedule:refresh_contract_wallets_ongoing_balance" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:01:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 00:31:00") }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("LAGO_REDIS_CACHE_URL").and_return("redis:6379")
      allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return(nil)
    end

    it "enqueues a refresh contract wallets ongoing balance job" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(6)

      Clockwork::Test.block_for(job).call
      expect(Clock::RefreshContractWalletsOngoingBalanceJob).to have_been_enqueued
    end

    context "with a custom refresh interval configured" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_WALLET_ONGOING_BALANCE_REFRESH_INTERVAL_SECONDS").and_return("150")
      end

      it 'uses the ENV["LAGO_WALLET_ONGOING_BALANCE_REFRESH_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(12)

        Clockwork::Test.block_for(job).call
        expect(Clock::RefreshContractWalletsOngoingBalanceJob).to have_been_enqueued
      end
    end

    context "when Sentry crons are enabled" do
      let(:job_class) { Clock::RefreshContractWalletsOngoingBalanceJob }

      before do
        # ClockJob includes the concern at boot, only when Sentry is configured.
        monitored_job = Class.new(ApplicationJob) do
          include SentryCronConcern

          def perform
          end
        end
        stub_const("Clock::RefreshContractWalletsOngoingBalanceJob", monitored_job)

        allow(ENV).to receive(:[]).with("SENTRY_ENABLE_CRONS").and_return("true")
      end

      it "sends the refresh interval as the monitor's schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        perform_enqueued_jobs { Clockwork::Test.block_for(job).call }

        expect(job_class.sentry_monitor_slug).to eq("lago_refresh_contract_wallets_ongoing_balance")
        expect(job_class.sentry_monitor_config.to_h[:schedule]).to eq({type: :interval, value: 5, unit: :minute})
      end
    end

    context "when wallet refresh is disabled" do
      before { allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return("true") }

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end

    context "without a cache server" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_REDIS_CACHE_URL").and_return(nil)
        allow(ENV).to receive(:[]).with("LAGO_MEMCACHE_SERVERS").and_return(nil)
      end

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end
  end

  describe "schedule:refresh_dedicated_org_contract_wallets" do
    let(:job) { "schedule:refresh_dedicated_org_contract_wallets" }
    let(:start_time) { Time.zone.parse("2025-03-27T00:05:00") }
    let(:end_time) { Time.zone.parse("2025-03-27T00:06:00") }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("LAGO_REDIS_CACHE_URL").and_return("redis:6379")
      allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return(nil)
      stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", ["org-1"])
    end

    it "enqueues a refresh dedicated org contract wallets job every 5 seconds" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(12)

      Clockwork::Test.block_for(job).call
      expect(Clock::RefreshDedicatedOrgContractWalletsOngoingBalanceJob).to have_been_enqueued
    end

    context "with a custom interval configured" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_DEDICATED_REFRESH_INTERVAL_SECONDS").and_return("10")
      end

      it 'uses the ENV["LAGO_DEDICATED_REFRESH_INTERVAL_SECONDS"] to set a custom period' do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).to be_ran_job(job)
        expect(Clockwork::Test.times_run(job)).to eq(6)

        Clockwork::Test.block_for(job).call
        expect(Clock::RefreshDedicatedOrgContractWalletsOngoingBalanceJob).to have_been_enqueued
      end
    end

    context "without dedicated organizations" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", []) }

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end

    context "when wallet refresh is disabled" do
      before { allow(ENV).to receive(:[]).with("LAGO_DISABLE_WALLET_REFRESH").and_return("true") }

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end

    context "without a cache server" do
      before do
        allow(ENV).to receive(:[]).with("LAGO_REDIS_CACHE_URL").and_return(nil)
        allow(ENV).to receive(:[]).with("LAGO_MEMCACHE_SERVERS").and_return(nil)
      end

      it "does not register the schedule" do
        Clockwork::Test.run(
          file: clock_file,
          start_time:,
          end_time:,
          tick_speed: 1.second
        )

        expect(Clockwork::Test).not_to be_ran_job(job)
      end
    end
  end

  describe "schedule:process_billing_operations" do
    let(:job) { "schedule:process_billing_operations" }
    let(:start_time) { Time.zone.parse("1 Apr 2022 00:00:00") }
    let(:end_time) { Time.zone.parse("1 Apr 2022 01:00:00") }

    it "enqueues a billing operations scheduling job once an hour" do
      Clockwork::Test.run(
        file: clock_file,
        start_time:,
        end_time:,
        tick_speed: 1.second
      )

      expect(Clockwork::Test).to be_ran_job(job)
      expect(Clockwork::Test.times_run(job)).to eq(1)

      Clockwork::Test.block_for(job).call
      expect(Clock::ScheduleBillingOperationsJob).to have_been_enqueued
    end

    context "with a saved due renewal" do
      let(:timestamp) { Time.utc(2026, 11, 15) }
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:, timezone: "UTC") }
      let(:contract) { create(:contract, organization:, customer:, started_at: timestamp) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:)) }
      let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: timestamp) }
      let(:card) do
        create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: timestamp.to_date,
          billing_anchor_date: timestamp.to_date, next_billing_at: timestamp + 1.month)
      end
      let(:operation) { create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, billing_at: timestamp, coverage_started_at: timestamp) }

      around { |example| travel_to(timestamp + 17.minutes) { example.run } }

      before do
        Clockwork::Test.run(file: clock_file, start_time:, end_time:, tick_speed: 1.second)
        rate
        operation
      end

      shared_examples "processing the saved renewal" do
        it "processes the saved coverage exactly once across two registered ticks" do
          segments = operation.segments.map(&:attributes)
          BillingOperations::ApplyRateChangeJob.perform_now(customer.id, rate.id)
          expect(card.reload.next_billing_at).to eq(timestamp)

          2.times do
            perform_enqueued_jobs(only: [Clock::ScheduleBillingOperationsJob, BillingOperations::ScheduleJob, BillingOperations::ProcessJob]) do
              Clockwork::Test.block_for(job).call
            end
          end

          expect(card.billing_operations.periodic.sole).to eq(operation)
          expect(operation.reload.processed_at).to be_present
          expect(operation.segments.map(&:attributes)).to eq(segments)
          expect(customer.invoices.sole.id).to eq(operation.invoice_id)
          expect(card.reload.next_billing_at).to eq(next_wake)
        end
      end

      context "when the live rate moves later" do
        let(:next_wake) { timestamp + 1.month }

        before { rate.update!(effective_from: timestamp + 2.days) }

        include_examples "processing the saved renewal"
      end

      context "when the last rate was discarded" do
        let(:next_wake) { nil }

        before { rate.discard! }

        include_examples "processing the saved renewal"
      end
    end
  end
end
