# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::ReplayDraftUsageService do
  subject(:result) { described_class.call(contract:, published_at:) }

  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:billable_metric, organization:, code: "draft-usage", aggregation_type: "count_agg") }
  let(:product) { create(:product, organization:, billable_metric:) }
  let(:billing_timing) { "advance" }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:) }
  let(:started_at) { Time.zone.parse("2026-11-01 00:00:00") }
  let(:published_at) { Time.zone.parse("2026-11-20 10:00:00") }
  let(:contract) { create(:contract, organization:, customer:, started_at:) }
  let(:replayed) { [] }

  around { |example| travel_to(Time.zone.parse("2026-11-20 10:00:20")) { example.run } }

  before do
    # Small batches, so that a batch boundary falls between events sharing a timestamp.
    stub_const("#{described_class}::BATCH_SIZE", 2)
    create(:contract_rate_card, organization:, contract:, rate_card:)
    allow(Events::PayInAdvanceService).to receive(:call!) { |event:, inline:, invoiced_at:| replayed << event.transaction_id if inline }
  end

  context "with the PostgreSQL event store" do
    before do
      {
        "before_start" => "2026-10-31 23:59:59",
        "future" => "2026-11-22 08:00:00",
        "at_start" => "2026-11-01 00:00:00",
        "later_during_draft" => "2026-11-19 10:00:00",
        "during_draft_b" => "2026-11-05 10:00:00",
        "during_draft_c" => "2026-11-05 10:00:00",
        "during_draft_a" => "2026-11-05 10:00:00",
        "while_publishing" => "2026-11-20 10:00:05"
      }.each_with_index do |(transaction_id, timestamp), index|
        # Ingested in the order above, which differs from the transaction ids' order.
        create(:event, organization_id: organization.id, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.zone.parse(timestamp), transaction_id:, created_at: started_at + index.seconds)
      end
      create(:event, organization_id: organization.id, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse("2026-11-20 10:00:10"), transaction_id: "after_replay_start",
        created_at: Time.current + 1.minute)
      create(:event, organization_id: organization.id, external_subscription_id: contract.external_id,
        code: "other-metric", timestamp: Time.zone.parse("2026-11-05 10:00:00"), transaction_id: "other_metric")
      create(:event, organization_id: create(:organization).id, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse("2026-11-05 10:00:00"), transaction_id: "other_organization")
    end

    it "bills the advance card's events from the start, in the order PostgreSQL prices them, up to the replay's start" do
      expect(result).to be_success
      expect(replayed).to eq(%w[at_start during_draft_b during_draft_c during_draft_a later_during_draft while_publishing future])
      expect(Events::PayInAdvanceService).to have_received(:call!).with(event: anything, inline: true, invoiced_at: published_at).exactly(7).times
    end

    context "when a terminated contract with the same external id billed the start of the period" do
      let(:terminated_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: contract.external_id,
          started_at: Time.zone.parse("2026-10-01"), terminated_at: Time.zone.parse("2026-11-10"))
      end
      let(:terminated_card) { create(:contract_rate_card, organization:, contract: terminated_contract, rate_card:) }

      before { terminated_card.discard! }

      it "starts after its end, as it billed those events in arrears or in advance" do
        expect(result).to be_success
        expect(replayed).to eq(%w[later_during_draft while_publishing future])
      end

      context "when its cards priced another metric" do
        let(:terminated_card) do
          create(:contract_rate_card, organization:, contract: terminated_contract, rate_card: create(:rate_card, organization:))
        end

        it "starts at the contract's start, as it billed none of these events" do
          expect(result).to be_success
          expect(replayed).to eq(%w[at_start during_draft_b during_draft_c during_draft_a later_during_draft while_publishing future])
        end
      end

      context "when it billed a later event in advance" do
        before do
          create(:fee, organization:, subscription: nil, invoice: nil, contract: terminated_contract,
            contract_rate_card: terminated_card, rate_card_rate: create(:rate_card_rate, organization:, rate_card:),
            invoiceable: product, fee_type: :product, pay_in_advance: true, pay_in_advance_event_transaction_id: "later_during_draft")
        end

        it "skips that event" do
          expect(result).to be_success
          expect(replayed).to eq(%w[while_publishing future])
        end
      end
    end

    context "when the contract's card already billed an event" do
      before do
        create(:fee, organization:, subscription: nil, invoice: nil, contract:,
          contract_rate_card: contract.applied_rate_cards.sole, rate_card_rate: create(:rate_card_rate, organization:, rate_card:),
          invoiceable: product, fee_type: :product, pay_in_advance: true, pay_in_advance_event_transaction_id: "during_draft_c")
      end

      it "skips that event" do
        expect(result).to be_success
        expect(replayed).to eq(%w[at_start during_draft_b during_draft_a later_during_draft while_publishing future])
      end

      context "when another card bills the same metric in advance" do
        before do
          other_product = create(:product, organization:, billable_metric:)
          create(:contract_rate_card, organization:, contract:,
            rate_card: create(:rate_card, organization:, product: other_product, billing_timing: "advance"))
        end

        it "replays the event, which that card has not billed" do
          expect(result).to be_success
          expect(replayed).to eq(%w[at_start during_draft_b during_draft_c during_draft_a later_during_draft while_publishing future])
        end
      end
    end

    context "when an event fails to bill" do
      before do
        allow(Events::PayInAdvanceService).to receive(:call!) do |event:, inline:, invoiced_at:|
          if event.transaction_id == "during_draft_b"
            BaseService::Result.new.single_validation_failure!(field: :units, error_code: "value_is_invalid").raise_if_error!
          end

          replayed << event.transaction_id if inline
        end
      end

      it "bills the other events, then fails" do
        expect { result }.to raise_error(BaseService::ValidationFailure)
        expect(replayed).to eq(%w[at_start during_draft_c during_draft_a later_during_draft while_publishing future])
      end
    end

    context "when the card bills in arrears" do
      let(:billing_timing) { "arrears" }

      it "replays nothing, as periods aggregate those events by timestamp" do
        expect(result).to be_success
        expect(replayed).to be_empty
      end
    end

    context "when the contract is not active" do
      let(:contract) { create(:contract, :canceled, organization:, customer:, started_at:) }

      it "replays nothing" do
        expect(result).to be_success
        expect(replayed).to be_empty
      end
    end
  end

  context "with the ClickHouse event store", clickhouse: true do
    let(:organization) { create(:organization, feature_flags: ["product_catalog"], clickhouse_events_store: true) }
    let(:events_factory) { :clickhouse_events_enriched }
    let(:scope_column) { :external_subscription_id }

    before do
      {
        "before_start" => "2026-10-31 23:59:59",
        "while_publishing" => "2026-11-20 10:00:05",
        # Milliseconds, which the batch boundary between b and c must keep.
        "during_draft_b" => "2026-11-05 10:00:00.250",
        "during_draft_c" => "2026-11-05 10:00:00.250",
        "during_draft_a" => "2026-11-05 10:00:00.250"
      }.each do |transaction_id, timestamp|
        create(
          events_factory,
          :organization => organization, scope_column => contract.external_id, :code => billable_metric.code,
          :transaction_id => transaction_id, :timestamp => Time.zone.parse(timestamp), :enriched_at => Time.zone.parse(timestamp)
        )
      end
      create(
        events_factory,
        :organization => organization, scope_column => contract.external_id, :code => billable_metric.code,
        :transaction_id => "future", :timestamp => Time.zone.parse("2026-11-22 08:00:00"),
        :enriched_at => Time.zone.parse("2026-11-19 10:00:00")
      )
      create(
        events_factory,
        :organization => organization, scope_column => contract.external_id, :code => billable_metric.code,
        :transaction_id => "after_replay_start", :timestamp => Time.zone.parse("2026-11-20 10:00:10"),
        :enriched_at => Time.current + 1.minute
      )
      create(
        events_factory,
        :organization => create(:organization), scope_column => contract.external_id, :code => billable_metric.code,
        :transaction_id => "other_organization", :timestamp => Time.zone.parse("2026-11-05 10:00:00")
      )
    end

    it "bills the events received from the start, in timestamp order, up to the replay's start" do
      expect(result).to be_success
      expect(replayed).to eq(%w[during_draft_a during_draft_b during_draft_c while_publishing future])
    end

    context "when the organization is on the product events pipeline" do
      let(:events_factory) { :clickhouse_product_events_enriched }
      let(:scope_column) { :external_contract_id }

      around do |example|
        ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
        example.run
      ensure
        ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil
      end

      it "reads the product events, keyed by contract" do
        expect(result).to be_success
        expect(replayed).to eq(%w[during_draft_a during_draft_b during_draft_c while_publishing future])
      end
    end

    context "when events reach ClickHouse through Kafka" do
      let(:rate_card) do
        create(:rate_card, organization:, product:, billing_timing:, proration: false).tap do |card|
          create(:rate_card_rate, organization:, rate_card: card, effective_from: started_at,
            billing_interval_count: 1, billing_interval_unit: "month")
        end
      end

      around do |example|
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = "kafka:9092"
        ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"] = "events_raw"
        example.run
      ensure
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = nil
        ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"] = nil
      end

      before do
        allow(Events::PayInAdvanceService).to receive(:call!).and_call_original
        contract.applied_rate_cards.sole.update!(effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
      end

      it "bills each replayed event now, as the pay in advance path keeps an event without an id" do
        expect { result }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)

        expect(Fee.where(contract:).pluck(:pay_in_advance_event_transaction_id))
          .to match_array(%w[during_draft_a during_draft_b during_draft_c while_publishing future])
        expect(Invoice.where(customer:).pluck(:issuing_date).uniq).to eq([published_at.to_date])
      end
    end
  end
end
