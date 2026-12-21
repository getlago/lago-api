# frozen_string_literal: true

require "rails_helper"
require "rake"
require "tempfile"

RSpec.describe "migrations:contract_rate_card_timezones" do # rubocop:disable RSpec/DescribeClass
  subject(:run_task) { task.invoke }

  let(:task) { Rake::Task["migrations:contract_rate_card_timezones"] }
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract) { create(:contract, customer:, organization:) }
  let(:card) { create(:contract_rate_card, contract:, organization:, billing_timezone: stored_timezone) }
  let(:stored_timezone) { nil }
  let(:timezone) { "America/New_York" }
  let(:organization_id) { organization.id }
  let(:dry_run) { nil }
  let(:mapping) { {card.id => timezone} }
  let(:mapping_file) { Tempfile.new(["contract_rate_card_timezones", ".json"]) }

  before do
    Rake.application.rake_require("tasks/migrations/contract_rate_card_timezones")
    Rake::Task.define_task(:environment)
    task.reenable

    if mapping
      mapping_file.write(JSON.generate(mapping))
      mapping_file.flush
    end
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("ORGANIZATION_ID").and_return(organization_id)
    allow(ENV).to receive(:[]).with("MAPPING_FILE").and_return(mapping_file.path) if mapping
    allow(ENV).to receive(:[]).with("MAPPING_FILE").and_return(nil) unless mapping
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with("DRY_RUN", anything) { |_, default| dry_run || default }
  end

  after { mapping_file.close! if mapping }

  it "defaults to reporting the approved mapping without writing it" do
    expect { run_task }.to output(/DRY RUN card=#{card.id} timezone=#{timezone}/).to_stdout
    expect(card.reload.billing_timezone).to be_nil
  end

  context "with a malformed organization ID" do
    let(:organization_id) { "not-a-uuid" }

    it "rejects the request without writing" do
      expect { run_task }.to raise_error(ArgumentError, "ORGANIZATION_ID must identify an existing organization")
      expect(card.reload.billing_timezone).to be_nil
    end
  end

  context "with an unknown organization ID" do
    let(:organization_id) { SecureRandom.uuid }

    it "rejects the request without writing" do
      expect { run_task }.to raise_error(ArgumentError, "ORGANIZATION_ID must identify an existing organization")
      expect(card.reload.billing_timezone).to be_nil
    end
  end

  context "without a mapping file" do
    let(:mapping) { nil }
    let(:rate) { create(:rate_card_rate, rate_card: card.rate_card, organization:) }
    let(:fee) do
      create(:product_fee, organization:, contract:, contract_rate_card: card, rate_card_rate: rate,
        invoice: create(:invoice, organization:, customer:), subscription: nil)
    end
    let(:other_card) { create(:contract_rate_card) }

    before do
      fee.discard!
      card.discard!
      other_card
    end

    it "inventories discarded cards with fee-only history in the selected tenant" do
      expect { run_task }.to output("UNRESOLVED card=#{card.id} billable_history=yes: no approved mapping\n").to_stdout
      expect(card.reload.billing_timezone).to be_nil
      expect(other_card.reload.billing_timezone).to be_nil
    end
  end

  context "when applying a reviewed mapping" do
    let(:dry_run) { "false" }

    context "without a mapping file" do
      let(:mapping) { nil }

      it "requires a mapping before applying changes" do
        expect { run_task }.to raise_error(ArgumentError, "MAPPING_FILE is required with DRY_RUN=false")
        expect(card.reload.billing_timezone).to be_nil
      end
    end

    context "with a mapping that is not a JSON object" do
      let(:mapping) { [[card.id, timezone]] }

      it "rejects the mapping without writing" do
        expect { run_task }.to raise_error(ArgumentError, /must be a JSON object mapping card UUIDs/)
        expect(card.reload.billing_timezone).to be_nil
      end
    end

    context "with a non-UUID mapping key" do
      let(:mapping) { super().merge("not-a-uuid" => timezone) }

      it "rejects the whole mapping without writing" do
        expect { run_task }.to raise_error(ArgumentError, /must be a JSON object mapping card UUIDs/)
        expect(card.reload.billing_timezone).to be_nil
      end
    end

    context "with the same card UUID in different cases" do
      let(:card) { create(:contract_rate_card, id: "ab000000-0000-4000-8000-000000000001", contract:, organization:) }
      let(:mapping) { super().merge(card.id.upcase => "UTC") }

      it "rejects the duplicate without writing" do
        expect { run_task }.to raise_error(ArgumentError, "MAPPING_FILE contains duplicate card IDs")
        expect(card.reload.billing_timezone).to be_nil
      end
    end

    context "with a discarded card and a kept replacement for the same rate card" do
      let(:replacement) do
        create(:contract_rate_card, contract:, organization:, rate_card: card.rate_card, billing_timezone: "UTC")
      end
      let(:rate) { create(:rate_card_rate, rate_card: card.rate_card, organization:) }
      let(:cycle_start) { Time.utc(2026, 1, 1, 5) }
      let(:operation) { create(:billing_operation, organization:, contract_rate_card: card, target_cycle_started_at: cycle_start) }
      let(:segment) do
        operation.segments.create!(organization:, rate_card_rate: rate, position: 0,
          started_at: operation.coverage_started_at, ended_at: operation.coverage_ended_at, proration_ratio: 1)
      end

      before do
        card.discard!
        replacement
        segment
        allow(Customers::LockService).to receive(:call!).and_call_original
      end

      it "locks billing, writes only the historical card's timezone, and skips it on rerun" do
        attributes = [card, replacement, operation, segment].map { it.reload.attributes }

        expect { run_task }.to output("BACKFILL card=#{card.id} timezone=#{timezone}\n").to_stdout
        expect(Customers::LockService).to have_received(:call!).with(customer_id: customer.id, scope: :billing_schedule).once
        expect([card, replacement, operation, segment].map { it.reload.attributes }).to eq(
          [attributes.first.merge("billing_timezone" => timezone), *attributes.drop(1)]
        )

        task.reenable
        expect { task.invoke }.to output("SKIP card=#{card.id} timezone=#{timezone}: already set\n").to_stdout
      end
    end

    context "when the timezone is already populated with a different value" do
      let(:stored_timezone) { "UTC" }

      it "reports the conflict without overwriting the stored value" do
        expect { expect { run_task }.to raise_error(ContractRateCardTimezonesBackfill::UnresolvedCard) }
          .to output(/BLOCKED card=#{card.id}: timezone conflict/).to_stdout
        expect(card.reload.billing_timezone).to eq(stored_timezone)
      end
    end

    context "when a saved cycle could not start a day in the proposed zone" do
      let(:operation) do
        create(:billing_operation, organization:, contract_rate_card: card, target_cycle_started_at: Time.utc(2026, 1, 1))
      end

      before { operation }

      it "leaves the card unresolved" do
        expect { expect { run_task }.to raise_error(ContractRateCardTimezonesBackfill::UnresolvedCard) }
          .to output(/BLOCKED card=#{card.id}: operation #{operation.id} target cycle does not match/).to_stdout
        expect(card.reload.billing_timezone).to be_nil
      end

      context "with another mapped card later in the batch" do
        let(:cards) { create_list(:contract_rate_card, 2, contract:, organization:).sort_by(&:id) }
        let(:card) { cards.first }
        let(:other_card) { cards.last }
        let(:mapping) { super().merge(other_card.id => timezone) }

        it "backfills the valid card and reports the blocked one" do
          expect do
            expect { run_task }.to raise_error(ContractRateCardTimezonesBackfill::UnresolvedCard, /1 mapped cards/)
          end.to output(/BLOCKED card=#{card.id}:.*\nBACKFILL card=#{other_card.id} timezone=#{timezone}\n/).to_stdout
          expect(card.reload.billing_timezone).to be_nil
          expect(other_card.reload.billing_timezone).to eq(timezone)
        end
      end
    end

    context "with a late-payment operation" do
      let(:operation) do
        create(:billing_operation, organization:, contract_rate_card: card, reason: :late_payment,
          target_cycle_started_at: Time.utc(2026, 1, 1, 5))
      end

      before { operation }

      it "blocks the write even when the cycle starts at local midnight" do
        expect { expect { run_task }.to raise_error(ContractRateCardTimezonesBackfill::UnresolvedCard) }
          .to output(/BLOCKED card=#{card.id}: unsupported historical operation #{operation.id}/).to_stdout
        expect(card.reload.billing_timezone).to be_nil
      end
    end

    context "with a mapped card outside the organization" do
      let(:other_card) { create(:contract_rate_card) }
      let(:mapping) { super().merge(other_card.id => timezone) }

      it "rejects the whole mapping before writing" do
        expect { run_task }.to raise_error(ArgumentError, /Mapped cards not found in ORGANIZATION_ID: #{other_card.id}/)
        expect(card.reload.billing_timezone).to be_nil
        expect(other_card.reload.billing_timezone).to be_nil
      end
    end

    context "with an unsupported timezone" do
      let(:timezone) { "Eastern Time (US & Canada)" }

      it "rejects display names instead of treating them as IANA timezones" do
        expect { run_task }.to raise_error(ArgumentError, /Invalid or unsupported billing timezone for card #{card.id}/)
        expect(card.reload.billing_timezone).to be_nil
      end
    end
  end
end
