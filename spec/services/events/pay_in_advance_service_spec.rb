# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::PayInAdvanceService do
  subject(:in_advance_service) { described_class.new(event:) }

  let(:organization) { create(:organization) }
  let(:billable_metric) { create(:billable_metric, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:, plan:, started_at:) }
  let(:event_properties) { {} }
  let(:timestamp) { Time.current - 1.second }
  let(:code) { billable_metric&.code }
  let(:external_subscription_id) { subscription.external_id }
  let(:started_at) { Time.current - 3.days }

  let(:event) do
    build(
      :common_event,
      id: SecureRandom.uuid,
      organization_id: organization.id,
      code:,
      external_subscription_id: subscription.external_id,
      properties: event_properties
    )
  end

  describe "#call" do
    let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, invoiceable: false) }
    let(:billable_metric) do
      create(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "item_id")
    end

    let(:event_properties) { {billable_metric.field_name => "12"} }

    before { charge }

    it "enqueues a job to perform the pay_in_advance aggregation" do
      expect { in_advance_service.call }
        .to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        .with(metered_item: have_attributes(charge:, event: have_attributes(id: event.id)))
    end

    context "when the organization is deactivated" do
      include_context "with self-serve enabled"

      let(:organization) { create(:organization, :deactivated) }

      it "does not enqueue a job for a charge without an invoice" do
        expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
      end

      context "when the charge is invoiceable" do
        let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, invoiceable: true) }

        it "does not enqueue a job to create the invoice" do
          expect { in_advance_service.call }.not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
        end
      end

      context "with self-serve disabled" do
        let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

        it "enqueues the job" do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end
      end
    end

    context "when the product catalog is enabled after resolving legacy charges" do
      let(:resolved_items) { Events::PayInAdvanceMeteredItemsResolver.call!(event:) }

      before do
        resolved_items
        allow(event.organization).to receive(:product_catalog_enabled?).and_return(true)
        allow(Events::PayInAdvanceMeteredItemsResolver).to receive(:call!).with(event:).and_return(resolved_items)
      end

      it "enqueues the legacy charge without requiring a contract rate card" do
        expect { in_advance_service.call }
          .to have_enqueued_job(Fees::CreatePayInAdvanceJob)
          .with(metered_item: have_attributes(charge:, contract_rate_card: nil))
          .once
      end

      context "when the legacy event already has a fee" do
        before do
          create(:fee, subscription:, invoice: nil, pay_in_advance_event_transaction_id: event.transaction_id)
        end

        it "does not enqueue the charge again" do
          expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end
      end
    end

    context "when the sum_agg value is not a number" do
      let(:event_properties) { {billable_metric.field_name => "test_001"} }

      it "does not enqueue a job to perform the pay_in_advance aggregation" do
        expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
      end
    end

    context "when charge is invoiceable" do
      before { charge.update!(invoiceable: true) }

      it "does not enqueue a job to perform the pay_in_advance aggregation" do
        expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
      end
    end

    context "when multiple charges have the billable metric" do
      before { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, invoiceable: false) }

      it "enqueues a job for each charge" do
        expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).twice
      end
    end

    context "when event matches a pay_in_advance charge that is invoiceable" do
      let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, invoiceable: true) }
      let(:billable_metric) do
        create(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "item_id")
      end

      let(:event_properties) { {billable_metric.field_name => "12"} }

      before { charge }

      it "enqueues a job to create the pay_in_advance charge invoice" do
        expect { in_advance_service.call }
          .to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
          .with(
            metered_item: have_attributes(charge:, event: have_attributes(id: event.id)),
            timestamp: event.timestamp
          )
      end

      context "when charge is not invoiceable" do
        before { charge.update!(invoiceable: false) }

        it "does not enqueue a job to create the pay_in_advance charge invoice" do
          expect { in_advance_service.call }
            .not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
        end
      end

      context "when multiple charges have the billable metric" do
        before { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, invoiceable: true) }

        it "enqueues a job for each charge" do
          expect { in_advance_service.call }
            .to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob).twice
        end
      end

      context "when value for sum_agg is negative" do
        let(:event_properties) { {billable_metric.field_name => "-5"} }

        it "enqueues a job" do
          expect { in_advance_service.call }
            .to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
        end
      end

      context "when value for sum_agg is not a number" do
        let(:event_properties) { {billable_metric.field_name => "test_001"} }

        it "does not enqueue a job" do
          expect { in_advance_service.call }
            .not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
        end
      end

      context "when event field name does not batch the BM one" do
        let(:event_properties) { {"wrong_field_name" => "-5"} }

        it "does not enqueue a job" do
          expect { in_advance_service.call }
            .not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
        end
      end
    end

    context "when the event matches a product catalog billing segment" do
      let(:organization) { create(:organization, feature_flags: [:product_catalog]) }
      let(:charge) { nil }
      let(:contract) { create(:contract, organization:, customer:, external_id: external_subscription_id) }
      let(:product) { create(:product, :metered, organization:, billable_metric:) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product:, display_on_invoice:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
      let(:display_on_invoice) { false }

      before do
        create(
          :billing_segment,
          organization:,
          customer:,
          contract:,
          contract_rate_card:,
          rate_card_rate:,
          started_at: timestamp.beginning_of_day,
          ended_at: timestamp.end_of_day
        )
      end

      it "enqueues a job to create the standalone pay in advance fee" do
        expect do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end.not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
      end

      context "with a product event consumed from Kafka" do
        let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: [:product_catalog]) }

        # What ProductEventsChargedInAdvanceConsumer enqueues: the product enriched event, with
        # its contract as external_subscription_id and no id.
        let(:event) do
          {
            "organization_id" => organization.id,
            "external_subscription_id" => contract.external_id,
            "transaction_id" => "tx_1",
            "code" => billable_metric.code,
            "aggregation_type" => "sum",
            "properties" => event_properties,
            "precise_total_amount_cents" => "0.0",
            "source" => "http_ruby",
            "value" => "12",
            "timestamp" => timestamp.to_f
          }
        end

        around do |example|
          previous = ENV.to_h.slice("LAGO_KAFKA_BOOTSTRAP_SERVERS", "LAGO_KAFKA_RAW_EVENTS_TOPIC")
          ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = "kafka:9092"
          ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"] = "raw_events"
          example.run
        ensure
          %w[LAGO_KAFKA_BOOTSTRAP_SERVERS LAGO_KAFKA_RAW_EVENTS_TOPIC].each { ENV[it] = previous[it] }
        end

        it "enqueues the fee job for the contract rate card" do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob)
            .with(metered_item: have_attributes(contract_rate_card:))
        end
      end

      context "when another product shares the billable metric" do
        let(:other_product) { create(:product, :metered, organization:, billable_metric:) }
        let(:other_card) { create(:rate_card, :advance, organization:, product: other_product, display_on_invoice: false) }
        let(:other_attachment) { create(:contract_rate_card, organization:, contract:, rate_card: other_card) }
        let(:other_rate) { create(:rate_card_rate, organization:, rate_card: other_card) }

        before do
          other_attachment
          other_rate
        end

        it "enqueues one fee job for each product" do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).twice
        end
      end

      context "when a newer arrears attachment replaces the advance attachment" do
        let(:contract_rate_card) do
          create(:contract_rate_card, organization:, contract:, rate_card:,
            effective_date: Date.current - 2.days, billing_anchor_date: Date.current - 2.days)
        end
        let(:replacement_card) { create(:rate_card, organization:, product:, billing_timing: :arrears) }
        let(:replacement_attachment) do
          create(:contract_rate_card, organization:, contract:, rate_card: replacement_card,
            effective_date: Date.current - 1.day, billing_anchor_date: Date.current - 1.day)
        end
        let(:replacement_rate) do
          create(:rate_card_rate, organization:, rate_card: replacement_card,
            effective_from: replacement_attachment.effective_date.in_time_zone)
        end

        before do
          replacement_attachment
          replacement_rate
        end

        it "does not enqueue a pay-in-advance fee or invoice job" do
          expect do
            expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
          end.not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
        end

        context "when the superseded advance card is displayed on the invoice" do
          let(:display_on_invoice) { true }

          it "does not enqueue a pay-in-advance fee or invoice job" do
            expect do
              expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
            end.not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
          end
        end
      end

      context "when the rate card is displayed on the invoice" do
        let(:display_on_invoice) { true }

        it "enqueues a job to create the pay in advance charge invoice" do
          expect do
            expect { in_advance_service.call }.to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
          end.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end
      end

      context "when the same card already has a fee" do
        let(:processed_transaction_id) { event.transaction_id }
        let(:fee_invoice) { nil }

        before do
          create(
            :fee,
            organization:,
            subscription: nil,
            invoice: fee_invoice,
            contract:,
            contract_rate_card:,
            rate_card_rate:,
            invoiceable: product,
            fee_type: :product,
            pay_in_advance: true,
            pay_in_advance_event_transaction_id: processed_transaction_id
          )
        end

        it "does not enqueue another fee job for that card" do
          expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end

        context "when the existing fee belongs to a different event" do
          let(:processed_transaction_id) { "another-transaction" }

          it "enqueues the fee for the new transaction" do
            expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).once
          end
        end

        context "when the existing fee is attached to an invoice" do
          let(:fee_invoice) { create(:invoice, organization:, customer:) }

          it "does not enqueue another fee job" do
            expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
          end
        end
      end

      context "when two products share the metric" do
        let(:other_product) { create(:product, :metered, organization:, billable_metric:) }
        let(:other_rate_card) { create(:rate_card, :advance, organization:, product: other_product, display_on_invoice: false) }
        let(:other_contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card: other_rate_card) }
        let(:other_rate_card_rate) { create(:rate_card_rate, organization:, rate_card: other_rate_card) }
        let(:other_segment) do
          create(
            :billing_segment,
            organization:,
            customer:,
            contract:,
            contract_rate_card: other_contract_rate_card,
            rate_card_rate: other_rate_card_rate,
            started_at: timestamp.beginning_of_day,
            ended_at: timestamp.end_of_day
          )
        end

        before do
          other_segment
          allow(Fee).to receive(:from_organization).and_call_original
        end

        it "enqueues one fee job for each card" do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).twice
          expect(Fee).to have_received(:from_organization).with(organization).once
        end

        context "when one card already has a fee for the transaction" do
          before do
            create(
              :fee,
              organization:,
              subscription: nil,
              invoice: nil,
              contract:,
              contract_rate_card: other_contract_rate_card,
              rate_card_rate: other_rate_card_rate,
              invoiceable: other_product,
              fee_type: :product,
              pay_in_advance: true,
              pay_in_advance_event_transaction_id: event.transaction_id
            )
          end

          it "still enqueues the missing card" do
            expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).once
          end

          context "when both cards already have fees" do
            before do
              create(
                :fee,
                organization:,
                subscription: nil,
                invoice: nil,
                contract:,
                contract_rate_card:,
                rate_card_rate:,
                invoiceable: product,
                fee_type: :product,
                pay_in_advance: true,
                pay_in_advance_event_transaction_id: event.transaction_id
              )
            end

            it "does not enqueue either card" do
              expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
            end
          end
        end
      end
    end

    context "when fees exists with the same transaction_id" do
      before do
        create(
          :fee,
          subscription:,
          invoice: nil,
          pay_in_advance_event_transaction_id: event.transaction_id
        )
      end

      it "does not enqueue a job" do
        expect do
          expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end.not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
      end
    end

    context "when event is comming from kafka" do
      before do
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] ||= "kafla:9092"
        ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"] ||= "raw_events"

        event.id = nil
      end

      it "does not process the event" do
        expect do
          expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end.not_to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob)
      end

      context "when organization is using clickhouse" do
        before { organization.update!(clickhouse_events_store: true) }

        it "enqueues a job to perform the pay_in_advance aggregation" do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end
      end
    end

    context "when a Postgres event is processed after the organization switched to clickhouse" do
      around do |example|
        previous = ENV.to_h.slice("LAGO_KAFKA_BOOTSTRAP_SERVERS", "LAGO_KAFKA_RAW_EVENTS_TOPIC")
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = "kafka:9092"
        ENV["LAGO_KAFKA_RAW_EVENTS_TOPIC"] = "raw_events"
        example.run
      ensure
        %w[LAGO_KAFKA_BOOTSTRAP_SERVERS LAGO_KAFKA_RAW_EVENTS_TOPIC].each { ENV[it] = previous[it] }
      end

      before { organization.update!(clickhouse_events_store: true) }

      it "enqueues a job to perform the pay_in_advance aggregation" do
        expect { in_advance_service.call }
          .to have_enqueued_job(Fees::CreatePayInAdvanceJob)
          .with(metered_item: have_attributes(charge:, event: have_attributes(id: event.id)))
      end

      context "when a fee already exists for the transaction" do
        before do
          create(:fee, subscription:, invoice: nil, pay_in_advance_event_transaction_id: event.transaction_id)
        end

        it "does not enqueue a job" do
          expect { in_advance_service.call }.not_to have_enqueued_job(Fees::CreatePayInAdvanceJob)
        end
      end
    end

    context "when the organization reads its events from clickhouse" do
      let(:merge_delay) { Events::Stores::ClickhouseStore::CLICKHOUSE_MERGE_DELAY }
      let(:delayed) { a_value_between((merge_delay - 5.seconds).from_now, (merge_delay + 5.seconds).from_now) }

      before do
        allow(Events::Stores::StoreFactory).to receive(:store_class).and_return(Events::Stores::ClickhouseStore)
      end

      it "waits for the clickhouse merge delay before creating the fee of a Postgres event" do
        expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).at(delayed)
      end

      context "when the charge is invoiceable" do
        let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, invoiceable: true) }

        it "waits for the clickhouse merge delay before creating the invoice of a Postgres event" do
          expect { in_advance_service.call }.to have_enqueued_job(Invoices::CreatePayInAdvanceChargeJob).at(delayed)
        end
      end

      context "when the event comes from kafka" do
        let(:event) do
          build(
            :common_event,
            id: nil,
            organization_id: organization.id,
            code:,
            external_subscription_id: subscription.external_id,
            properties: event_properties
          )
        end

        it "does not wait again" do
          expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).at(:no_wait)
        end
      end
    end

    context "when the organization reads its events from Postgres" do
      it "does not delay the fee of a Postgres event" do
        expect { in_advance_service.call }.to have_enqueued_job(Fees::CreatePayInAdvanceJob).at(:no_wait)
      end
    end
  end
end
