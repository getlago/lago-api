# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "migrations:billing_operation_segment_units" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:billing_operation_segment_units"] }
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:rate_card) { create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:)) }
  let(:card) { create(:contract_rate_card, organization:, contract:, rate_card:, units: 8) }
  let(:rate) { create(:rate_card_rate, organization:, rate_card:) }
  let(:operation) { create(:billing_operation, organization:, contract_rate_card: card) }
  let(:row) do
    operation.segments.create!(organization:, position: 0, rate_card_rate: rate,
      started_at: operation.coverage_started_at, ended_at: operation.coverage_ended_at, proration_ratio: 1)
  end
  let(:dry_run) { "false" }

  before do
    Rake.application.rake_require("tasks/migrations/billing_operation_segment_units")
    Rake::Task.define_task(:environment)
    task.reenable
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("DRY_RUN", "true").and_return(dry_run)
    row
  end

  context "when running in dry-run mode" do
    let(:dry_run) { "true" }

    it "reports missing units without writing them" do
      expect { task.invoke }.to output(/DRY RUN operation=#{operation.id} units=8/).to_stdout
      expect(row.reload.units).to be_nil
    end
  end

  it "fills a pending renewal without marking it as billed" do
    expect { task.invoke }.to output(/BACKFILL operation=#{operation.id}/).to_stdout
    expect(row.reload.units).to eq(8)
    expect(operation.reload).to have_attributes(invoice_id: nil, processed_at: nil)
  end

  context "with only a scheduled term" do
    let(:card) { create(:contract_rate_card, organization:, contract:, rate_card:) }

    before do
      card.terms.create!(organization:, units: 12, effective_date: Date.current, application_timing: :next_billing_cycle)
    end

    it "backfills a pending operation with zero" do
      expect { task.invoke }.to output(/BACKFILL operation=#{operation.id}/).to_stdout
      expect(row.reload.units).to eq(0)
    end

    it "leaves a billed operation for review" do
      operation.update!(invoice: create(:invoice, organization:, customer:, invoice_type: :contract), processed_at: Time.current)
      expect { task.invoke }.to raise_error(/1 billing operations require review/).and output(/BLOCKED operation=#{operation.id}/).to_stdout
      expect(row.reload.units).to be_nil
    end
  end

  it "fills missing units on a billed renewal and preserves saved quantities on reruns" do
    operation.update!(invoice: create(:invoice, organization:, customer:, invoice_type: :contract), processed_at: Time.current)
    saved = operation.segments.create!(organization:, position: 1, rate_card_rate: rate,
      started_at: row.ended_at, ended_at: row.ended_at + 1.day, proration_ratio: 1, units: 0)

    expect { task.invoke }.to output(/BACKFILL operation=#{operation.id}/).to_stdout
    expect(row.reload.units).to eq(8)
    expect(saved.reload.units).to eq(0)
    task.reenable
    expect { task.invoke }.not_to output.to_stdout
  end

  it "leaves billed units for review when the term changed after billing" do
    operation.update!(invoice: create(:invoice, organization:, customer:, invoice_type: :contract), processed_at: Time.current)
    travel 1.day do
      card.terms.first.update!(units: 10)
      expect { task.invoke }.to raise_error(/1 billing operations require review/).and output(/BLOCKED operation=#{operation.id}/).to_stdout
    end
    expect(row.reload.units).to be_nil
  end

  it "skips a completed renewal that did not generate an invoice" do
    operation.update!(processed_at: Time.current)
    expect { task.invoke }.not_to output.to_stdout
    expect(row.reload.units).to be_nil
  end
end
