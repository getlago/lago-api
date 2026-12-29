# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "recipes:organizations:skipped_billing_periods" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["recipes:organizations:skipped_billing_periods"] }
  let(:organization) { create(:organization) }
  let(:csv_path) { Rails.root.join("tmp", "skipped_billing_periods_spec_#{SecureRandom.hex(4)}.csv").to_s }

  before do
    Rake.application.rake_require("tasks/recipes/organizations")
    Rake::Task.define_task(:environment)
    task.reenable
    allow($stdin).to receive(:gets).and_return("#{organization.id}\n", "y\n", "#{csv_path}\n")
  end

  around do |example|
    level = Rails.logger.level
    example.run
  ensure
    Rails.logger.level = level
  end

  after { FileUtils.rm_f(csv_path) }

  it "aborts when the organization was never reactivated" do
    expect { task.invoke }.to raise_error(SystemExit).and output(/never reactivated/).to_stderr
  end

  it "aborts while the reactivation is still being processed" do
    create(:organization_billing_pause, organization:)

    expect { task.invoke }.to raise_error(SystemExit).and output(/still being processed/).to_stderr
  end

  it "writes no file when nothing was skipped" do
    create(:organization_billing_pause, :settled, organization:)

    expect { task.invoke }.to output(/No billing period was skipped/).to_stdout
    expect(File.exist?(csv_path)).to be(false)
  end

  context "with a skipped period" do
    let(:subscription) do
      create(:subscription, organization:, customer: create(:customer, organization:, timezone: "UTC"), started_at: Time.utc(2025, 12, 1),
        subscription_at: Time.utc(2025, 12, 1), created_at: Time.utc(2025, 12, 1))
    end

    before do
      create(:organization_billing_pause, :settled, organization:, started_at: Time.utc(2026, 1, 20), ended_at: Time.utc(2026, 2, 10))
      subscription
    end

    it "writes and prints one row per period" do
      expect { task.invoke }.to output(/1 skipped period\(s\), 0 with usage/).to_stdout

      expect(CSV.read(csv_path, headers: true).map(&:to_h)).to match([
        hash_including(
          "external_id" => subscription.external_id, "billing_date" => "2026-02-01", "deactivated_at" => "2026-01-20T00:00:00Z",
          "period_started_at" => "2026-01-01T00:00:00Z", "period_ended_at" => "2026-01-31T23:59:59Z", "events_count" => "0"
        )
      ])
    end
  end
end
