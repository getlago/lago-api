# frozen_string_literal: true

require "rails_helper"

describe SentryCronConcern do
  subject(:monitor_config) do
    perform_enqueued_jobs { job_class.set(sentry:).perform_later }
    job_class.sentry_monitor_config
  end

  let(:job_class) { SentryCronTestJob }
  let(:sentry) { {"slug" => "lago_test", "interval" => 300} }
  let(:crons_enabled) { "true" }

  before do
    test_job = Class.new(ApplicationJob) do
      include SentryCronConcern

      def perform
      end
    end
    stub_const("SentryCronTestJob", test_job)

    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("SENTRY_ENABLE_CRONS").and_return(crons_enabled)
  end

  it "sends the interval to Sentry in minutes" do
    expect(monitor_config.to_h[:schedule]).to eq({type: :interval, value: 5, unit: :minute})
    expect(job_class.sentry_monitor_slug).to eq("lago_test")
  end

  context "when the interval is not a whole number of minutes" do
    let(:sentry) { {"slug" => "lago_test", "interval" => 90} }

    it "rounds it up" do
      expect(monitor_config.to_h[:schedule]).to eq({type: :interval, value: 2, unit: :minute})
    end
  end

  context "with a crontab" do
    let(:sentry) { {"slug" => "lago_test", "cron" => "*/5 * * * *"} }

    it "sends the crontab to Sentry" do
      expect(monitor_config.to_h[:schedule]).to eq({type: :crontab, value: "*/5 * * * *"})
      expect(job_class.sentry_monitor_slug).to eq("lago_test")
    end
  end

  context "when Sentry crons are disabled" do
    let(:crons_enabled) { nil }

    it "does not configure a monitor" do
      expect(monitor_config).to be_nil
    end
  end
end
