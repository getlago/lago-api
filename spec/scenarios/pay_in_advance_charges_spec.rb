# frozen_string_literal: true

require "rails_helper"

describe "Pay in advance charges Scenarios", transaction: false do
  let(:organization) { create(:organization, webhook_url: nil) }
  let(:customer) { create(:customer, organization:) }

  let(:plan) { create(:plan, organization:, amount_cents: 1000) }
  let(:aggregation_type) { "count_agg" }
  let(:field_name) { nil }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type:, field_name:) }

  describe "with count_agg / standard" do
    it "creates an pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :standard_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {amount: "10"}
      )

      subscription = customer.subscriptions.first

      ### 15 February: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      # NOTE: This does not seem to matter
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 4.days)

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1000)
        expect(fee.amount_details).to eq({})
      end

      ### 17 february: Send an other event.
      feb17 = DateTime.new(2023, 2, 17)

      travel_to(feb17) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1000)
      end
    end
  end

  describe "with count_agg / graduated when events are ingested in the same second" do
    it "assigns each event its own marginal amount" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :graduated_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {
          graduated_ranges: [
            {from_value: 0, to_value: 2, per_unit_amount: "0", flat_amount: "0"},
            {from_value: 3, to_value: nil, per_unit_amount: "2", flat_amount: "0"}
          ]
        }
      )

      subscription = customer.subscriptions.first

      ### 15 february: Ingest 3 events sharing the same timestamp.
      # All events are persisted before any fee is calculated, so each fee must
      # be priced at its own position in the graduated ranges (0, 0, 2), not all
      # of them as the last unit of the batch.
      feb15 = DateTime.new(2023, 2, 15)

      travel_to(feb15) do
        expect do
          api_call do
            post_with_token(
              organization,
              "/api/v1/events/batch",
              {
                events: Array.new(3) do
                  {
                    code: billable_metric.code,
                    transaction_id: SecureRandom.uuid,
                    external_subscription_id: subscription.external_id,
                    timestamp: feb15.to_i
                  }
                end
              }
            )
          end
        end.to change { subscription.reload.fees.count }.from(0).to(3)

        fees = subscription.fees.where(charge:)
        expect(fees.map(&:pay_in_advance_event_transaction_id).uniq.count).to eq(3)
        expect(fees.map(&:units)).to all(eq(1))
        expect(fees.map(&:amount_cents).sort).to eq([0, 0, 200])
      end
    end
  end

  describe "with unique_count_agg / standard" do
    let(:aggregation_type) { "unique_count_agg" }
    let(:field_name) { "unique_id" }

    it "creates an pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :standard_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {amount: "12"}
      )

      subscription = customer.subscriptions.order(created_at: :desc).first

      ### 15 february: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      # NOTE: This does not seem to matter
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 10.days, properties: {unique_id: "id_1"})

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_1"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1200)
        expect(fee.amount_details).to eq({})
      end

      ### 16 february: Send an event.
      feb16 = DateTime.new(2023, 2, 16)

      travel_to(feb16) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_1", operation_type: "remove"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(0)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(0)
      end

      ### 17 february: Send an other event.
      feb17 = DateTime.new(2023, 2, 17)

      travel_to(feb17) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_1"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(2).to(3)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(0)
      end

      ### 18 february: Send an other event.
      feb18 = DateTime.new(2023, 2, 18)

      travel_to(feb18) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_2"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(3).to(4)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1200)
      end

      ### 19 february: Send an event with the same unique id. It creates a 0 amount fee.
      feb19 = DateTime.new(2023, 2, 19)
      travel_to(feb19) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_2"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(4).to(5)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(0)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(0)
      end

      ### 20 february: Send an other event.
      feb20 = DateTime.new(2023, 2, 20)

      travel_to(feb20) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_3"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(5).to(6)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1200)
      end

      ### 21 february: Send an event.
      feb21 = DateTime.new(2023, 2, 21)

      travel_to(feb21) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {unique_id: "id_3", operation_type: "remove"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(6).to(7)

        fee = subscription.fees.order(created_at: :desc).first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(0)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(0)
      end
    end
  end

  describe "with recurring unique_count_agg after renewal" do
    let(:organization) do
      create(:organization, webhook_url: nil, clickhouse_events_store: clickhouse_events_store)
    end
    let(:clickhouse_events_store) { false }
    let(:plan) { create(:plan, organization:, amount_cents: 0, pay_in_advance: true) }
    let(:billable_metric) do
      create(:unique_count_billable_metric, :recurring, organization:, field_name: "user_id")
    end
    let(:charge) do
      create(
        :standard_charge,
        :pay_in_advance,
        invoiceable: true,
        prorated: true,
        plan:,
        billable_metric:,
        properties: {amount: "10"}
      )
    end
    let(:subscription) { customer.subscriptions.sole }

    before do
      charge

      travel_to(Time.utc(2026, 6, 5, 10)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
        perform_billing
      end

      (1..7).each do |index|
        travel_to(Time.utc(2026, 6, 10 + index, 10)) do
          create_event(
            {
              code: billable_metric.code,
              external_subscription_id: subscription.external_id,
              properties: {user_id: "user_#{index}"}
            }
          )
        end
      end

      travel_to(Time.utc(2026, 7, 1, 0, 10)) { perform_billing }
    end

    shared_examples "a period-start removal" do
      it "does not bill an add below the units billed at the period start" do
        renewal_fee = subscription.invoices.order(created_at: :desc).first.fees.where(charge:).sole
        expect(renewal_fee).to have_attributes(units: 7, amount_cents: 7000)

        inputs = [
          {transaction_id: SecureRandom.uuid, user_id: "user_1", operation_type: "remove"},
          {transaction_id: SecureRandom.uuid, user_id: "user_8", operation_type: "add"}
        ]

        inputs.each.with_index do |input, index|
          travel_to(Time.utc(2026, 7, 2, 10, index)) do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: input.fetch(:transaction_id),
                external_subscription_id: subscription.external_id,
                properties: input.slice(:user_id, :operation_type)
              }
            )
          end
        end

        transaction_ids = inputs.pluck(:transaction_id)
        fees = Fee.where(charge:, pay_in_advance_event_transaction_id: transaction_ids)
          .index_by(&:pay_in_advance_event_transaction_id)
        cached_aggregations = CachedAggregation.where(charge:, event_transaction_id: transaction_ids)
          .index_by(&:event_transaction_id)

        expect(transaction_ids.map { fees.fetch(it).amount_cents }).to eq([0, 0])
        expect(transaction_ids.map do |transaction_id|
          cached = cached_aggregations.fetch(transaction_id)
          [cached.current_aggregation, cached.max_aggregation]
        end).to eq([[-1, 0], [0, 0]]) # units applied in the period: user_1 removed, then user_8 added
      end

      it "keeps the units billed at renewal in the current usage after a removal and a replacement" do
        travel_to(Time.utc(2026, 7, 2, 9)) { fetch_current_usage(customer:) }
        usage_before = json[:customer_usage][:charges_usage].sole

        [
          {user_id: "user_1", operation_type: "remove"},
          {user_id: "user_8", operation_type: "add"}
        ].each.with_index do |properties, index|
          travel_to(Time.utc(2026, 7, 2, 10, index)) do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties:
              }
            )
          end
        end

        travel_to(Time.utc(2026, 7, 2, 11)) { fetch_current_usage(customer:) }
        usage_after = json[:customer_usage][:charges_usage].sole

        # 7 users billed at renewal at 10 each; user_8 replaces user_1, so nothing is added
        expect(usage_before.slice(:units, :amount_cents)).to eq(units: "7.0", amount_cents: 7000)
        expect(usage_after.slice(:units, :amount_cents)).to eq(units: "7.0", amount_cents: 7000)
      end
    end

    it_behaves_like "a period-start removal"

    context "with ClickHouse-backed event aggregation", clickhouse: true do
      let(:clickhouse_events_store) { true }

      it_behaves_like "a period-start removal"
    end
  end

  describe "with sum_agg and a negative first event in a period" do
    let(:organization) do
      create(:organization, webhook_url: nil, clickhouse_events_store:)
    end
    let(:clickhouse_events_store) { false }
    let(:plan) { create(:plan, organization:, amount_cents: 0, pay_in_advance: true) }
    let(:charge_properties) { {amount: "10"} }
    let(:charge) do
      create(
        :standard_charge,
        :pay_in_advance,
        invoiceable: true,
        plan:,
        billable_metric:,
        properties: charge_properties
      )
    end
    let(:subscription) { customer.subscriptions.sole }

    # Sends one event per value, one minute apart, and returns their transaction ids in order.
    def send_seat_events(values, starting_at: Time.utc(2026, 7, 2, 10), **properties)
      values.map.with_index do |seats, index|
        transaction_id = SecureRandom.uuid
        travel_to(starting_at + index.minutes) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id:,
              external_subscription_id: subscription.external_id,
              properties: {seats:, **properties}
            }
          )
        end
        transaction_id
      end
    end

    def fee_amounts(transaction_ids)
      fees = Fee.where(charge:, pay_in_advance_event_transaction_id: transaction_ids)
        .index_by(&:pay_in_advance_event_transaction_id)
      transaction_ids.map { fees.fetch(it).amount_cents }
    end

    def cached_totals(transaction_ids)
      cached_aggregations = CachedAggregation.where(charge:, event_transaction_id: transaction_ids)
        .index_by(&:event_transaction_id)
      transaction_ids.map do |transaction_id|
        cached = cached_aggregations.fetch(transaction_id)
        [cached.current_aggregation, cached.max_aggregation]
      end
    end

    def charge_usage(at: Time.utc(2026, 7, 2, 11))
      travel_to(at) { fetch_current_usage(customer:) }
      json[:customer_usage][:charges_usage].sole
    end

    def subscribe_on_june_5
      travel_to(Time.utc(2026, 6, 5, 10)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
        perform_billing
      end
    end

    describe "with recurring sum_agg after renewal" do
      let(:billable_metric) do
        create(:sum_billable_metric, :recurring, organization:, field_name: "seats")
      end

      before do
        charge
        subscribe_on_june_5

        travel_to(Time.utc(2026, 6, 10, 10)) do
          create_event(
            {
              code: billable_metric.code,
              external_subscription_id: subscription.external_id,
              properties: {seats: 10}
            }
          )
        end

        travel_to(Time.utc(2026, 7, 1, 0, 10)) { perform_billing }
      end

      shared_examples "a recurring sum period whose first event is negative" do
        it "does not bill an add that only restores the units billed at renewal" do
          renewal_fee = subscription.invoices.order(created_at: :desc).first.fees.where(charge:).sole
          expect(renewal_fee).to have_attributes(units: 10, amount_cents: 10_000)

          transaction_ids = [SecureRandom.uuid, SecureRandom.uuid]
          [-5, 5].zip(transaction_ids).each.with_index do |(seats, transaction_id), index|
            travel_to(Time.utc(2026, 7, 2, 10, index)) do
              create_event(
                {
                  code: billable_metric.code,
                  transaction_id:,
                  external_subscription_id: subscription.external_id,
                  properties: {seats:}
                }
              )
            end
          end

          fees = Fee.where(charge:, pay_in_advance_event_transaction_id: transaction_ids)
            .index_by(&:pay_in_advance_event_transaction_id)
          cached_aggregations = CachedAggregation.where(charge:, event_transaction_id: transaction_ids)
            .index_by(&:event_transaction_id)

          travel_to(Time.utc(2026, 7, 2, 11)) { fetch_current_usage(customer:) }
          usage = json[:customer_usage][:charges_usage].sole

          expect(transaction_ids.map { fees.fetch(it).amount_cents }).to eq([0, 0])
          expect(transaction_ids.map do |transaction_id|
            cached = cached_aggregations.fetch(transaction_id)
            [cached.current_aggregation, cached.max_aggregation]
          end).to eq([[-5, 0], [0, 0]]) # the period's highest total starts at the 10 seats billed at renewal
          # 10 seats billed at renewal at 10 each; -5 then +5 leaves the seats unchanged
          expect(usage.slice(:units, :amount_cents)).to eq(units: "10.0", amount_cents: 10_000)
        end

        it "bills only the units above the units billed at renewal" do
          transaction_ids = send_seat_events([-5, 5, 3])

          # Only the 3 seats above the period's highest total (0) are billed: 3 x 10 USD
          expect(fee_amounts(transaction_ids)).to eq([0, 0, 3_000])
          expect(cached_totals(transaction_ids)).to eq([[-5, 0], [0, 0], [3, 3]])
          # 13 seats - 3 cached current + 3 cached max = 13 units at 10 USD
          expect(charge_usage.slice(:units, :amount_cents)).to eq(units: "13.0", amount_cents: 13_000)
        end

        it "keeps the units billed at renewal in the current usage after a lone removal" do
          transaction_ids = send_seat_events([-5])

          expect(fee_amounts(transaction_ids)).to eq([0])
          expect(cached_totals(transaction_ids)).to eq([[-5, 0]])
          # 5 seats - (-5) cached current + 0 cached max = 10 units at 10 USD, the seats billed at renewal
          expect(charge_usage.slice(:units, :amount_cents)).to eq(units: "5.0", amount_cents: 10_000)
        end

        it "does not bill an add that stays below the units billed at renewal" do
          transaction_ids = send_seat_events([-5, 3])

          expect(fee_amounts(transaction_ids)).to eq([0, 0])
          expect(cached_totals(transaction_ids)).to eq([[-5, 0], [-2, 0]])
          # 8 seats - (-2) cached current + 0 cached max = 10 units at 10 USD, the seats billed at renewal
          expect(charge_usage.slice(:units, :amount_cents)).to eq(units: "8.0", amount_cents: 10_000)
        end

        it "bills a positive first event in full" do
          transaction_ids = send_seat_events([3])

          # 3 seats x 10 USD
          expect(fee_amounts(transaction_ids)).to eq([3_000])
          expect(cached_totals(transaction_ids)).to eq([[3, 3]])
          # 13 seats - 3 cached current + 3 cached max = 13 units at 10 USD
          expect(charge_usage.slice(:units, :amount_cents)).to eq(units: "13.0", amount_cents: 13_000)
        end
      end

      it_behaves_like "a recurring sum period whose first event is negative"

      context "with ClickHouse-backed event aggregation", clickhouse: true do
        let(:clickhouse_events_store) { true }

        it_behaves_like "a recurring sum period whose first event is negative"
      end
    end

    describe "with non-recurring sum_agg" do
      let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "seats") }

      before do
        charge
        subscribe_on_june_5
      end

      shared_examples "a non-recurring sum period whose first event is negative" do
        it "bills only the units above the period's highest total" do
          transaction_ids = send_seat_events([-5, 5, 5], starting_at: Time.utc(2026, 6, 10, 10))

          # The period's highest total starts at 0: -5 and +5 stay at or below it, the last +5 is 5 x 10 USD
          expect(fee_amounts(transaction_ids)).to eq([0, 0, 5_000])
          expect(cached_totals(transaction_ids)).to eq([[-5, 0], [0, 0], [5, 5]])
        end
      end

      it_behaves_like "a non-recurring sum period whose first event is negative"

      context "with ClickHouse-backed event aggregation", clickhouse: true do
        let(:clickhouse_events_store) { true }

        it_behaves_like "a non-recurring sum period whose first event is negative"
      end
    end

    describe "with recurring sum_agg grouped by region after renewal" do
      let(:billable_metric) do
        create(:sum_billable_metric, :recurring, organization:, field_name: "seats")
      end
      let(:charge_properties) { {amount: "10", pricing_group_keys: ["region"]} }

      def group_usage(usage)
        usage[:grouped_usage].to_h do
          [it[:grouped_by].to_h.stringify_keys.fetch("region"), it.slice(:units, :amount_cents)]
        end
      end

      before do
        charge
        subscribe_on_june_5

        send_seat_events([10], starting_at: Time.utc(2026, 6, 10, 10), region: "eu")
        send_seat_events([4], starting_at: Time.utc(2026, 6, 11, 10), region: "us")

        travel_to(Time.utc(2026, 7, 1, 0, 10)) { perform_billing }
      end

      shared_examples "a grouped sum period whose first event is negative" do
        it "applies the period's highest total to each group" do
          renewal_fees = subscription.invoices.order(created_at: :desc).first.fees.where(charge:)
          expect(renewal_fees.map { [it.grouped_by, it.units, it.amount_cents] }).to match_array(
            [[{"region" => "eu"}, 10, 10_000], [{"region" => "us"}, 4, 4_000]]
          )

          restoring_ids = send_seat_events([-5, 5], region: "eu")
          usage_after_restore = group_usage(charge_usage)
          adding_ids = send_seat_events([3], starting_at: Time.utc(2026, 7, 2, 12), region: "eu")

          # Only the 3 eu seats above the eu period's highest total (0) are billed: 3 x 10 USD
          expect(fee_amounts(restoring_ids + adding_ids)).to eq([0, 0, 3_000])
          expect(Fee.where(charge:, created_at: Time.utc(2026, 7, 2)..).pluck(:grouped_by).uniq).to eq([{"region" => "eu"}])
          expect(usage_after_restore).to eq(
            # eu: 10 seats - 0 cached current + 0 cached max; us: the 4 seats billed at renewal
            "eu" => {units: "10.0", amount_cents: 10_000},
            "us" => {units: "4.0", amount_cents: 4_000}
          )
        end
      end

      it_behaves_like "a grouped sum period whose first event is negative"

      context "with ClickHouse-backed event aggregation", clickhouse: true do
        let(:clickhouse_events_store) { true }

        it_behaves_like "a grouped sum period whose first event is negative"
      end
    end
  end

  describe "with unique_count_agg / percentage duplicate events" do
    subject(:event_fee_records) do
      inputs.each do |input|
        travel_to(input.fetch(:received_at, input.fetch(:at))) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: input.fetch(:transaction_id),
              external_subscription_id: subscription.external_id,
              timestamp: input.fetch(:at).to_i,
              properties: {user_id: input.fetch(:user_id), operation_type: "add"}
            }
          )
        end
      end

      events = Event.where(organization:, transaction_id: inputs.map { |input| input.fetch(:transaction_id) })
        .order(:timestamp).to_a
      fees_by_event = Fee.where(pay_in_advance_event_id: events.map(&:id)).index_by(&:pay_in_advance_event_id)
      cached_aggregations = CachedAggregation.where(
        organization:, external_subscription_id: subscription.external_id, charge:,
        event_transaction_id: inputs.map { |input| input.fetch(:transaction_id) }
      ).index_by(&:event_transaction_id)
      events.map { |event| [event, fees_by_event[event.id], cached_aggregations[event.transaction_id]] }
    end

    let(:organization) { create(:organization, feature_flags: [], webhook_url: nil) }
    let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
    let(:subscription) { customer.subscriptions.sole }
    let(:plan) { create(:plan, organization:, amount_cents: 0, amount_currency: "USD", pay_in_advance: false) }
    let(:aggregation_type) { "unique_count_agg" }
    let(:field_name) { "user_id" }
    let(:billable_metric) do
      create(:billable_metric, organization:, aggregation_type:, field_name:, recurring: true)
    end
    let(:charge) do
      create(:percentage_charge, :pay_in_advance, invoiceable: true, plan:, billable_metric:,
        properties: {rate: "2.5", fixed_amount: "0.30"})
    end
    let(:inputs) do
      [
        {
          transaction_id: "qa_rm11_match_8b06627d_m5_v1_p1_sub_tx1", user_id: "A",
          at: Time.utc(2026, 10, 7, 9, 6, 17), received_at: Time.utc(2026, 10, 7, 9, 7, 16)
        },
        {
          transaction_id: "qa_rm11_match_8b06627d_m5_v1_p1_sub_tx2", user_id: "A",
          at: Time.utc(2026, 10, 7, 9, 6, 18), received_at: Time.utc(2026, 10, 7, 9, 7, 17)
        },
        {
          transaction_id: "qa_rm11_match_8b06627d_m5_v1_p1_sub_tx3", user_id: "B",
          at: Time.utc(2026, 10, 7, 9, 6, 19), received_at: Time.utc(2026, 10, 7, 9, 7, 17)
        }
      ]
    end

    before do
      travel_to(Time.utc(2026, 10, 7)) do
        create_subscription({
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code,
          billing_time: "anniversary"
        })
      end
      charge
    end

    it "creates a zero-amount fee and invoice for the duplicate user event" do
      records = event_fee_records

      expect(records.size).to eq(3)
      expect(records.map { |event, _fee, _cached| event.transaction_id })
        .to eq(inputs.map { |input| input.fetch(:transaction_id) })
      expect(records.map { |_event, fee, _cached| fee&.amount_cents }).to eq([33, 0, 33])

      fees = records.filter_map { |_event, fee, _cached| fee }
      expect(fees.map(&:amount_cents)).to eq([33, 0, 33])
      expect(fees.map(&:units)).to eq([1, 0, 1])
      expect(fees.map(&:events_count)).to eq([1, 1, 1])
      expect(records.second[1]).to have_attributes(unit_amount_cents: 0, precise_unit_amount: 0)
      expect(records.second[1].amount_details).to include(
        "paid_events" => "0.0",
        "fixed_fee_total_amount" => "0.0",
        "fixed_fee_unit_amount" => "0.3"
      )
      expect(records.map { |_event, _fee, cached| [cached&.current_aggregation, cached&.max_aggregation] })
        .to eq([[1, 1], [1, 1], [2, 2]])
      expect(records.map { |_event, _fee, cached| cached&.timestamp })
        .to eq(inputs.map { |input| input.fetch(:at) })
      expect(records.map { |event, _fee, cached| [event.timestamp, event.created_at, cached.created_at] })
        .to eq(inputs.map { |input| [input.fetch(:at), input.fetch(:received_at), input.fetch(:received_at)] })
      expect(fees.map(&:invoice).map(&:status)).to eq(["finalized"] * 3)

      expect(Invoice.where(customer:).count).to eq(3)
      expect(fees.map { |fee| fee.invoice.total_amount_cents }).to eq([33, 0, 33])
      expect(fees.sum { |fee| fee.invoice.total_amount_cents }).to eq(66)
    end
  end

  describe "with legacy unique_count_agg / package duplicate events" do
    subject(:event_fee_records) do
      process_events = lambda do
        inputs.each do |input|
          travel_to(input.fetch(:received_at), with_usec: true)
          event_attributes = {
            transaction_id: input.fetch(:transaction_id),
            organization_id: organization.id,
            external_subscription_id: subscription.external_id,
            code: billable_metric.code,
            timestamp: input.fetch(:timestamp),
            properties: {user_id: input.fetch(:user_id)}
          }

          if organization.clickhouse_events_store?
            create_clickhouse_event(event_attributes.merge(value: input.fetch(:user_id), enriched_at: Time.current))
          else
            create_event({
              code: billable_metric.code,
              transaction_id: input.fetch(:transaction_id),
              external_subscription_id: subscription.external_id,
              timestamp: input.fetch(:timestamp).to_i,
              properties: {user_id: input.fetch(:user_id)}
            })
          end
        end
      end

      if organization.clickhouse_events_store?
        Events::Stores::StoreFactory.with_override(store_class: Events::Stores::ClickhouseStore, &process_events)
      else
        process_events.call
      end

      transaction_ids = inputs.map { |input| input.fetch(:transaction_id) }
      fees_by_transaction = Fee.where(
        subscription:, charge:, pay_in_advance_event_transaction_id: transaction_ids
      ).index_by(&:pay_in_advance_event_transaction_id)
      cached_aggregations = CachedAggregation.where(
        organization:, external_subscription_id: subscription.external_id, charge:,
        event_transaction_id: transaction_ids
      ).index_by(&:event_transaction_id)

      inputs.map do |input|
        transaction_id = input.fetch(:transaction_id)
        event = if organization.clickhouse_events_store?
          Clickhouse::EventsEnriched.find_by!(transaction_id:)
        else
          Event.find_by!(organization:, transaction_id:)
        end
        [event, fees_by_transaction[transaction_id], cached_aggregations[transaction_id]]
      end
    end

    let(:organization) do
      create(:organization, feature_flags: [], webhook_url: nil, clickhouse_events_store: clickhouse_events_store)
    end
    let(:clickhouse_events_store) { false }
    let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
    let(:plan) do
      create(:plan, organization:, amount_cents: 0, amount_currency: "USD", interval: "monthly", pay_in_advance: false)
    end
    let(:subscription) do
      started_at = Time.utc(2026, 9, 7)
      create(
        :subscription,
        organization:,
        customer:,
        plan:,
        external_id: "qa_rm11_full_adv_5935be3d_amx_k4_sub",
        status: :active,
        billing_time: :anniversary,
        started_at:,
        subscription_at: started_at,
        activated_at: started_at,
        created_at: Time.utc(2026, 10, 6, 15, 18, 13, 906_000)
      )
    end
    let(:billable_metric) do
      create(
        :billable_metric,
        organization:,
        code: "qa_rm11_full_adv_5935be3d_amx_k4_bm",
        aggregation_type: "unique_count_agg",
        field_name: "user_id",
        recurring: false
      )
    end
    let(:charge) do
      create(
        :package_charge,
        :pay_in_advance,
        invoiceable: true,
        prorated: false,
        plan:,
        billable_metric:,
        properties: {amount: "5.00", free_units: 0, package_size: 2}
      )
    end
    let(:inputs) do
      [
        {
          transaction_id: "qa_rm11_full_adv_5935be3d_amx_k4_e1",
          user_id: "A", timestamp: Time.utc(2026, 9, 7),
          received_at: Time.utc(2026, 10, 6, 15, 18, 14, 156_149)
        },
        {
          transaction_id: "qa_rm11_full_adv_5935be3d_amx_k4_e2",
          user_id: "A", timestamp: Time.utc(2026, 9, 7),
          received_at: Time.utc(2026, 10, 6, 15, 18, 14, 444_518)
        },
        {
          transaction_id: "qa_rm11_full_adv_5935be3d_amx_k4_e3",
          user_id: "B", timestamp: Time.utc(2026, 9, 7),
          received_at: Time.utc(2026, 10, 6, 15, 18, 14, 690_127)
        }
      ]
    end

    before do
      subscription
      charge
    end

    shared_examples "a legacy package outcome" do
      it "bills three events against the legacy subscription by transaction" do
        records = event_fee_records
        transaction_ids = inputs.map { |input| input.fetch(:transaction_id) }
        fees = records.map { |_event, fee, _cached| fee }
        cached_aggregations = records.map { |_event, _fee, cached| cached }

        expect(records.size).to eq(3)
        expect(records.map { |event, _fee, _cached| event.transaction_id }).to eq(transaction_ids)
        expect(Fee.where(subscription:, charge:, pay_in_advance_event_transaction_id: transaction_ids).count).to eq(3)
        expect(fees.map(&:amount_cents)).to eq([500, 0, 0])
        expect(fees.map(&:units)).to eq([1, 0, 1])
        expect(fees.map(&:events_count)).to eq([1, 1, 1])
        expect(cached_aggregations.map do |cached|
          [cached.charge_id, cached.contract_id, cached.product_id, cached.current_aggregation, cached.max_aggregation]
        end).to eq([[charge.id, nil, nil, 1, 1], [charge.id, nil, nil, 1, 1], [charge.id, nil, nil, 2, 2]])

        invoices = fees.map(&:invoice)
        expect(invoices.map(&:id).uniq.size).to eq(3)
        expect(invoices.map(&:invoice_type)).to eq(["subscription"] * 3)
        expect(invoices.map(&:status)).to eq(["finalized"] * 3)
        expect(invoices.map(&:total_amount_cents)).to eq([500, 0, 0])
        expect(invoices.sum(&:total_amount_cents)).to eq(500)

        expect(records.map do |event, _fee, _cached|
          [event.timestamp, event.respond_to?(:created_at) ? event.created_at : event.enriched_at]
        end).to eq(
          inputs.map do |input|
            # ClickHouse stores enriched_at at millisecond precision.
            received_at = if organization.clickhouse_events_store?
              input.fetch(:received_at).floor(3)
            else
              input.fetch(:received_at)
            end
            [input.fetch(:timestamp), received_at]
          end
        )
      end
    end

    it_behaves_like "a legacy package outcome"

    context "with ClickHouse-backed event aggregation", clickhouse: true do
      let(:clickhouse_events_store) { true }

      it_behaves_like "a legacy package outcome"
    end
  end

  describe "with sum_agg / standard" do
    let(:aggregation_type) { "sum_agg" }
    let(:field_name) { "amount" }

    it "creates a pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :standard_charge,
        :pay_in_advance,
        invoiceable: true,
        plan:,
        billable_metric:,
        properties: {amount: "1"}
      )

      subscription = customer.subscriptions.first

      ### 15 february: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      # NOTE: This does not seem to matter
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 4.days, properties: {amount: "5000"})

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "10"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).not_to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(10)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1000)
        expect(fee.amount_details).to eq({})
      end

      travel_to(DateTime.new(2023, 2, 17)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "-4"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(0)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(0)
      end

      travel_to(DateTime.new(2023, 2, 18)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "8"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(2).to(3)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(4)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(400)
      end
    end

    context "when there is matching filter" do
      let(:transaction_id) { "#{SecureRandom.uuid}test" }
      let(:billable_metric_filter) do
        create(:billable_metric_filter, billable_metric:, key: "region", values: %w[europe])
      end

      it "creates a pay_in_advance fee" do
        ### 24 january: Create subscription.
        jan24 = DateTime.new(2023, 1, 24)

        travel_to(jan24) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        charge = create(
          :standard_charge,
          :pay_in_advance,
          invoiceable: true,
          plan:,
          billable_metric:,
          properties: {amount: "0"}
        )
        charge_filter = create(:charge_filter, charge:, properties: {amount: "20"})
        create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["europe"])

        subscription = customer.subscriptions.first

        ### 15 february: Send an event.
        feb15 = DateTime.new(2023, 2, 15)

        # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
        # NOTE: This does not seem to matter
        create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 4.days, properties: {amount: "50", region: "europe"})

        travel_to(feb15) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id:,
              external_subscription_id: subscription.external_id,
              properties: {amount: "10", region: "europe"}
            }
          )

          expect(subscription.reload.fees.count).to eq(1)
          event = Event.find_by(transaction_id:)
          expect(CachedAggregation.find_by(event_transaction_id: event.transaction_id).current_aggregation).to eq(10)

          fee = subscription.fees.first

          expect(fee.invoice_id).not_to be_nil
          expect(fee.charge_id).to eq(charge.id)
          expect(fee.pay_in_advance).to eq(true)
          expect(fee.units).to eq(10)
          expect(fee.events_count).to eq(1)
          expect(fee.amount_cents).to eq(20_000)
          expect(fee.charge_filter_id).to eq(charge_filter.id)
        end
      end
    end

    context "when there is no matching filter" do
      let(:transaction_id) { "#{SecureRandom.uuid}test" }
      let(:cloud_metric_filter) do
        create(:billable_metric_filter, billable_metric:, key: "cloud", values: %w[AWS])
      end
      let(:region_metric_filter) do
        create(:billable_metric_filter, billable_metric:, key: "region", values: %w[europe])
      end

      it "creates a pay_in_advance fee" do
        ### 24 january: Create subscription.
        jan24 = DateTime.new(2023, 1, 24)

        travel_to(jan24) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        charge = create(
          :standard_charge,
          :pay_in_advance,
          invoiceable: true,
          plan:,
          billable_metric:,
          properties: {amount: "10"}
        )
        charge_filter = create(:charge_filter, charge:, properties: {amount: "20"})
        create(:charge_filter_value, charge_filter:, billable_metric_filter: region_metric_filter, values: ["europe"])
        create(:charge_filter_value, charge_filter:, billable_metric_filter: cloud_metric_filter, values: ["AWS"])

        subscription = customer.subscriptions.first

        ### 15 february: Send an event.
        feb15 = DateTime.new(2023, 2, 15)

        # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
        # NOTE: This does not seem to matter
        create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15, properties: {amount: "50", region: "africa", cloud: "AWS"})

        travel_to(feb15) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id:,
              external_subscription_id: subscription.external_id,
              properties: {amount: "10", region: "africa", cloud: "AWS"}
            }
          )

          expect(Event.find_by(transaction_id:).metadata["current_aggregation"]).to be_nil
          expect(subscription.reload.fees.count).to eq(1)
          expect(subscription.invoices.count).to eq(1)

          fee = subscription.fees.first

          expect(fee.invoice_id).not_to be_nil
          expect(fee.charge_id).to eq(charge.id)
          expect(fee.pay_in_advance).to eq(true)
          expect(fee.units).to eq(10)
          expect(fee.events_count).to eq(1)
          expect(fee.amount_cents).to eq(10_000)
          expect(fee.charge_filter_id).to be_nil
        end
      end
    end
  end

  describe "with sum_agg / package" do
    let(:aggregation_type) { "sum_agg" }
    let(:field_name) { "amount" }

    it "creates an pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :package_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {amount: "100", free_units: 3, package_size: 2}
      )

      subscription = customer.subscriptions.first

      ### 15 february: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      # Test create events until the 18th so we make this event is after that
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 4.days, properties: {amount: "5"})

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "3"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(3)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(0) # free units
        expect(fee.amount_details).to eq({})
      end

      travel_to(DateTime.new(2023, 2, 17)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "1"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(10_000)
      end

      travel_to(DateTime.new(2023, 2, 18)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "2"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(2).to(3)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(2)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(10_000)
      end
    end
  end

  describe "with sum_agg / graduated" do
    let(:aggregation_type) { "sum_agg" }
    let(:field_name) { "amount" }

    it "creates an pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :graduated_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {
          graduated_ranges: [
            {
              from_value: 0,
              to_value: 5,
              per_unit_amount: "0.02",
              flat_amount: "0.01"
            },
            {
              from_value: 6,
              to_value: nil,
              per_unit_amount: "0.01",
              flat_amount: "0.01"
            }
          ]
        }
      )

      subscription = customer.subscriptions.first

      ### 15 february: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      # Test create events until the 18th so we make this event is after that
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 4.days, properties: {amount: "5"})

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "3"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(3)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(2 * 3 + 1) # 3 units * $0.02 + $0.01 flat fee (charged on first event)
        expect(fee.amount_details).to eq({})
      end

      travel_to(DateTime.new(2023, 2, 17)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "1"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(2 * 1) # 1 unit * $0.02, flat fee not charged again
      end

      travel_to(DateTime.new(2023, 2, 18)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "2"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(2).to(3)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(2)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(2 * 1 + 1 * 1 + 1)
      end
    end
  end

  describe "with recurring sum_agg / graduated" do
    let(:organization) { create(:organization, webhook_url: nil, feature_flags:) }
    let(:feature_flags) { [] }
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:plan) { create(:plan, organization:, amount_cents: 0, interval: "monthly") }
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "amount") }
    let(:subscription) { customer.subscriptions.sole }
    let(:charge) do
      create(:graduated_charge, :pay_in_advance, invoiceable: true, plan:, billable_metric:,
        properties: {
          graduated_ranges: [
            {from_value: 0, to_value: 22, per_unit_amount: "1", flat_amount: "0"},
            {from_value: 23, to_value: nil, per_unit_amount: "0.5", flat_amount: "0"}
          ]
        })
    end

    let(:billed) do
      {
        march_invoice: {amount_cents: 1300, units: 13, events_count: 2},
        late_event_fee: {amount_cents: 700, units: 7, events_count: 1},
        # 20 units before the event, 2 units at $1 up to 22 then 3 units at $0.5
        april_event_fee: {amount_cents: 350, units: 5, events_count: 1},
        current_usage: {amount_cents: 2350, units: 25, events_count: 4},
        april_invoice: {amount_cents: 2350, units: 25, events_count: 4}
      }
    end

    def send_event(amount, timestamp: Time.current)
      create_event({
        code: billable_metric.code,
        external_subscription_id: subscription.external_id,
        timestamp: timestamp.to_i,
        properties: {amount:}
      })
      Fee.where(subscription:, charge:).order(:created_at).last
    end

    def billed_values(fee)
      {amount_cents: fee.amount_cents, units: fee.units, events_count: fee.events_count}
    end

    def period_invoice_values
      perform_billing
      billed_values(subscription.invoices.order(:created_at).last.fees.charge.find_by!(charge:))
    end

    def bill_recurring_sum
      travel_to(Time.utc(2026, 3, 1)) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
        charge
      end
      travel_to(Time.utc(2026, 3, 5)) { send_event(10) }
      travel_to(Time.utc(2026, 3, 10)) { send_event(3) }

      march_invoice = travel_to(Time.utc(2026, 4, 1, 1)) { period_invoice_values }
      # Dated in March, ingested after the March invoice
      late_event_fee = travel_to(Time.utc(2026, 4, 2)) { send_event(7, timestamp: Time.utc(2026, 3, 20)) }
      april_event_fee = travel_to(Time.utc(2026, 4, 3)) { send_event(5) }
      usage = travel_to(Time.utc(2026, 4, 10)) { fetch_current_usage(customer:) }[:customer_usage][:charges_usage].sole

      {
        march_invoice:,
        late_event_fee: billed_values(late_event_fee),
        april_event_fee: billed_values(april_event_fee),
        current_usage: {amount_cents: usage[:amount_cents], units: BigDecimal(usage[:units]), events_count: usage[:events_count]},
        april_invoice: travel_to(Time.utc(2026, 5, 1, 1)) { period_invoice_values }
      }
    end

    it "bills from the full history" do
      expect(bill_recurring_sum).to eq(billed)
      expect(RecurringAggregationSnapshot.where(subscription:)).to be_empty
    end

    context "with snapshots" do
      let(:feature_flags) { %w[recurring_aggregation_snapshots persisted_recurring_values] }
      let(:read_periods) { [] }

      before do
        allow(RecurringAggregationSnapshots::FetchService).to receive(:call!).and_wrap_original do |method, **args|
          method.call(**args).tap { read_periods << it.period&.to_datetime }
        end
      end

      it "bills what the full history bills, starting from the snapshot of the previous period" do
        expect(bill_recurring_sum).to eq(billed)
        expect(read_periods.compact.uniq).to eq([Time.utc(2026, 3, 31).end_of_day.floor(6)])
        expect(RecurringAggregationSnapshot.where(subscription:).order(:to_datetime).pluck(:units, :events_count))
          .to eq([[13, 2], [25, 4]])
      end
    end
  end

  describe "with prorated recurring sum_agg / standard" do
    let(:organization) { create(:organization, webhook_url: nil, feature_flags:) }
    let(:feature_flags) { [] }
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:plan) { create(:plan, organization:, amount_cents: 0, interval: "monthly") }
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "amount") }
    let(:subscription) { customer.subscriptions.sole }
    let(:charge) do
      create(:standard_charge, :pay_in_advance, invoiceable: true, prorated: true, plan:, billable_metric:,
        properties: {amount: "1"})
    end

    let(:billed) do
      {
        march_invoice: {amount_cents: 1300, units: 13, events_count: 2},
        # Prorated over the 12 days left in March
        late_event_fee: {amount_cents: 271, units: 7, events_count: 1},
        # Prorated over the 20 days left in April
        april_event_fee: {amount_cents: 333, units: 5, events_count: 1},
        current_usage: {amount_cents: 2000 + 333, units: 25, events_count: 4},
        april_invoice: {amount_cents: 2500, units: 25, events_count: 4}
      }
    end

    def send_event(amount, timestamp: Time.current)
      create_event({
        code: billable_metric.code,
        external_subscription_id: subscription.external_id,
        timestamp: timestamp.to_i,
        properties: {amount:}
      })
      Fee.where(subscription:, charge:).order(:created_at).last
    end

    def billed_values(fee)
      {amount_cents: fee.amount_cents, units: fee.units, events_count: fee.events_count}
    end

    def period_invoice_values
      perform_billing
      billed_values(subscription.invoices.order(:created_at).last.fees.charge.find_by!(charge:))
    end

    def bill_recurring_sum
      travel_to(Time.utc(2026, 3, 1)) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
        charge
      end
      travel_to(Time.utc(2026, 3, 5)) { send_event(10) }
      travel_to(Time.utc(2026, 3, 10)) { send_event(3) }

      march_invoice = travel_to(Time.utc(2026, 4, 1, 1)) { period_invoice_values }
      # Dated in March, ingested after the March invoice
      late_event_fee = travel_to(Time.utc(2026, 4, 2)) { send_event(7, timestamp: Time.utc(2026, 3, 20)) }
      april_event_fee = travel_to(Time.utc(2026, 4, 11)) { send_event(5) }
      usage = travel_to(Time.utc(2026, 4, 20)) { fetch_current_usage(customer:) }[:customer_usage][:charges_usage].sole

      {
        march_invoice:,
        late_event_fee: billed_values(late_event_fee),
        april_event_fee: billed_values(april_event_fee),
        current_usage: {amount_cents: usage[:amount_cents], units: BigDecimal(usage[:units]), events_count: usage[:events_count]},
        april_invoice: travel_to(Time.utc(2026, 5, 1, 1)) { period_invoice_values }
      }
    end

    it "bills from the full history" do
      expect(bill_recurring_sum).to eq(billed)
      expect(RecurringAggregationSnapshot.where(subscription:)).to be_empty
    end

    context "with snapshots" do
      let(:feature_flags) { %w[recurring_aggregation_snapshots persisted_recurring_values] }
      let(:read_periods) { [] }

      before do
        allow(RecurringAggregationSnapshots::FetchService).to receive(:call!).and_wrap_original do |method, **args|
          method.call(**args).tap { read_periods << it.period&.to_datetime }
        end
      end

      it "bills what the full history bills, starting from the snapshot of the previous period" do
        expect(bill_recurring_sum).to eq(billed)
        expect(read_periods.compact.uniq).to eq([Time.utc(2026, 3, 31).end_of_day.floor(6)])
        expect(RecurringAggregationSnapshot.where(subscription:).order(:to_datetime).pluck(:units, :events_count))
          .to eq([[13, 2], [25, 4]])
      end
    end
  end

  describe "with prorated recurring sum_agg and a negative first event in a period" do
    let(:organization) { create(:organization, webhook_url: nil, clickhouse_events_store:) }
    let(:clickhouse_events_store) { false }
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:plan) { create(:plan, organization:, amount_cents: 0, interval: "monthly") }
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "amount") }
    let(:subscription) { customer.subscriptions.sole }
    let(:charge) do
      create(:standard_charge, :pay_in_advance, invoiceable: true, prorated: true, plan:, billable_metric:,
        properties: {amount: "10"})
    end

    before do
      travel_to(Time.utc(2026, 3, 1)) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
        charge
      end
      travel_to(Time.utc(2026, 3, 5)) do
        create_event({code: billable_metric.code, external_subscription_id: subscription.external_id, properties: {amount: 10}})
      end
      # Carries the 10 units into April (30 days)
      travel_to(Time.utc(2026, 4, 1, 1)) { perform_billing }
    end

    # Sends the April events on 11 April, one minute apart, and returns their transaction ids in order.
    def send_april_events(values)
      values.map.with_index do |amount, index|
        transaction_id = SecureRandom.uuid
        travel_to(Time.utc(2026, 4, 11, 10, index)) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id:,
              external_subscription_id: subscription.external_id,
              properties: {amount:}
            }
          )
        end
        transaction_id
      end
    end

    def fee_amounts(transaction_ids)
      fees = Fee.where(charge:, pay_in_advance_event_transaction_id: transaction_ids)
        .index_by(&:pay_in_advance_event_transaction_id)
      transaction_ids.map { fees.fetch(it).amount_cents }
    end

    def cached_maximums(transaction_ids)
      cached_aggregations = CachedAggregation.where(charge:, event_transaction_id: transaction_ids)
        .index_by(&:event_transaction_id)
      transaction_ids.map do |transaction_id|
        cached = cached_aggregations.fetch(transaction_id)
        [cached.max_aggregation, cached.max_aggregation_with_proration]
      end
    end

    def april_usage
      usage = travel_to(Time.utc(2026, 4, 20)) { fetch_current_usage(customer:) }[:customer_usage][:charges_usage].sole
      usage.slice(:units, :amount_cents).symbolize_keys
    end

    shared_examples "a prorated sum period whose first event is negative" do
      it "does not bill an add that only restores the units carried into the period" do
        transaction_ids = send_april_events([-5, 5])

        expect(fee_amounts(transaction_ids)).to eq([0, 0])
        expect(cached_maximums(transaction_ids)).to eq([[0, 0], [0, 0]])
        # 10 units - max(0 cached current, 0) + 0 cached prorated max = 10 units at 10 USD
        expect(april_usage).to eq(units: "10.0", amount_cents: 10_000)
      end

      it "bills only the units above the units carried into the period, prorated" do
        transaction_ids = send_april_events([-5, 5, 3])

        # 3 units x 20/30 days (11 to 30 April) x 10 USD
        expect(fee_amounts(transaction_ids)).to eq([0, 0, 2_000])
        # 3 units above the highest total, 3 x 20/30 = 2 prorated
        expect(cached_maximums(transaction_ids)).to eq([[0, 0], [0, 0], [3, 2]])
        # 13 units - 3 cached current + 2 cached prorated max = 12 units at 10 USD
        expect(april_usage).to eq(units: "13.0", amount_cents: 12_000)
      end

      it "bills nothing for a lone removal" do
        transaction_ids = send_april_events([-5])

        expect(fee_amounts(transaction_ids)).to eq([0])
        expect(cached_maximums(transaction_ids)).to eq([[0, 0]])
        # Known gap: the usage amount drops to the current count instead of the 10 units
        # billed at renewal, unlike the non-prorated charge. Tracked separately.
        # 5 units - max(-5 cached current, 0) + 0 cached prorated max = 5 units at 10 USD
        expect(april_usage).to eq(units: "5.0", amount_cents: 5_000)
      end

      it "does not bill an add that stays below the units carried into the period" do
        transaction_ids = send_april_events([-5, 3])

        expect(fee_amounts(transaction_ids)).to eq([0, 0])
        expect(cached_maximums(transaction_ids)).to eq([[0, 0], [0, 0]])
        # 8 units - max(-2 cached current, 0) + 0 cached prorated max = 8 units at 10 USD
        expect(april_usage).to eq(units: "8.0", amount_cents: 8_000)
      end
    end

    it_behaves_like "a prorated sum period whose first event is negative"

    context "with ClickHouse-backed event aggregation", clickhouse: true do
      let(:clickhouse_events_store) { true }

      it_behaves_like "a prorated sum period whose first event is negative"
    end
  end

  # TODO: Add free_units calculation fix
  describe "with sum_agg / percentage" do
    let(:aggregation_type) { "sum_agg" }
    let(:field_name) { "amount" }

    describe "with free_units_per_events" do
      it "creates an pay_in_advance fee" do
        ### 24 january: Create subscription.
        jan24 = DateTime.new(2023, 1, 24)

        travel_to(jan24) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        charge = create(
          :percentage_charge,
          :pay_in_advance,
          invoiceable: false,
          plan:,
          billable_metric:,
          properties: {
            rate: "5",
            fixed_amount: "1",
            free_units_per_events: 2
          }
        )

        subscription = customer.subscriptions.first

        # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
        # NOTE: This does not seem to matter
        create(:event, code: billable_metric.code, organization:, subscription:, timestamp: DateTime.new(2023, 2, 17), properties: {amount: "5"})

        travel_to(DateTime.new(2023, 2, 14)) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "8"}
            }
          )
          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 8,
            events_count: 1,
            amount_cents: 0,
            amount_details: {
              "rate" => "5.0", "units" => "8.0", "free_units" => "8.0", "paid_units" => "0.0",
              "free_events" => "1.0", "paid_events" => "0.0", "fixed_fee_unit_amount" => "0.0",
              "per_unit_total_amount" => "0.0", "fixed_fee_total_amount" => "0.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end

        ### 15 february: Send an event.
        feb15 = DateTime.new(2023, 2, 15)

        travel_to(feb15) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "5"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(1).to(2)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 5,
            events_count: 1,
            amount_cents: 0,
            amount_details: {
              "rate" => "5.0", "units" => "5.0", "free_units" => "5.0", "paid_units" => "0.0",
              "free_events" => "1.0", "paid_events" => "0.0", "fixed_fee_unit_amount" => "0.0",
              "per_unit_total_amount" => "0.0", "fixed_fee_total_amount" => "0.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end

        travel_to(DateTime.new(2023, 2, 16)) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "3"}
            }
          )

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 3,
            events_count: 1,
            amount_cents: 100 + 15,
            amount_details: {
              "rate" => "5.0", "units" => "3.0", "free_units" => "0.0", "paid_units" => "3.0",
              "free_events" => "0.0", "paid_events" => "1.0", "fixed_fee_unit_amount" => "1.0",
              "per_unit_total_amount" => "0.15", "fixed_fee_total_amount" => "1.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end
      end
    end

    describe "with free_units_per_total_aggregation" do
      it "creates an pay_in_advance fee" do
        ### 24 january: Create subscription.
        jan24 = DateTime.new(2023, 1, 24)

        travel_to(jan24) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        charge = create(
          :percentage_charge,
          :pay_in_advance,
          invoiceable: false,
          plan:,
          billable_metric:,
          properties: {
            rate: "5",
            fixed_amount: "1",
            free_units_per_total_aggregation: "120.0"
          }
        )

        subscription = customer.subscriptions.first

        ### 14 february: Send an event.
        travel_to(DateTime.new(2023, 2, 14)) do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "100"}
            }
          )
          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 100,
            events_count: 1,
            amount_cents: 0,
            amount_details: {
              "rate" => "5.0", "units" => "100.0", "free_units" => "100.0", "paid_units" => "0.0",
              "free_events" => "1.0", "paid_events" => "0.0", "fixed_fee_unit_amount" => "0.0",
              "per_unit_total_amount" => "0.0", "fixed_fee_total_amount" => "0.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end

        ### 15 february: Send an event.
        feb15 = DateTime.new(2023, 2, 15)

        # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
        # NOTE: This does not seem to matter
        create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 4.days, properties: {amount: "50"})

        travel_to(feb15) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "10"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(1).to(2)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 10,
            events_count: 1,
            amount_cents: 0,
            amount_details: {
              "rate" => "5.0", "units" => "10.0", "free_units" => "10.0", "paid_units" => "0.0",
              "free_events" => "1.0", "paid_events" => "0.0", "fixed_fee_unit_amount" => "0.0",
              "per_unit_total_amount" => "0.0", "fixed_fee_total_amount" => "0.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end

        ### 16 february: Send an event.
        feb16 = DateTime.new(2023, 2, 16)

        travel_to(feb16) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "20"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(2).to(3)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 20,
            events_count: 1,
            amount_cents: 150,
            amount_details: {
              "rate" => "5.0", "units" => "20.0", "free_units" => "10.0", "paid_units" => "10.0",
              "free_events" => "0.0", "paid_events" => "1.0", "fixed_fee_unit_amount" => "1.0",
              "per_unit_total_amount" => "0.5", "fixed_fee_total_amount" => "1.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end

        ### 17 february: Send an event.
        feb17 = DateTime.new(2023, 2, 17)

        travel_to(feb17) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "20"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(3).to(4)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 20,
            events_count: 1,
            amount_cents: 200,
            amount_details: {
              "rate" => "5.0", "units" => "20.0", "free_units" => "0.0", "paid_units" => "20.0",
              "free_events" => "0.0", "paid_events" => "1.0", "fixed_fee_unit_amount" => "1.0",
              "per_unit_total_amount" => "1.0", "fixed_fee_total_amount" => "1.0",
              "min_max_adjustment_total_amount" => "0.0"
            }
          )
        end
      end
    end

    describe "with min / max per transaction", :premium do
      it "creates a pay_in_advance fee" do
        ### 24 january: Create subscription.
        jan24 = DateTime.new(2023, 1, 24)

        travel_to(jan24) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        charge = create(
          :percentage_charge,
          :pay_in_advance,
          invoiceable: false,
          plan:,
          billable_metric:,
          properties: {
            rate: "1",
            fixed_amount: "0.5",
            per_transaction_max_amount: "2",
            per_transaction_min_amount: "1.75"
          }
        )

        subscription = customer.subscriptions.first

        ### 14 february: Send an event.
        travel_to(DateTime.new(2023, 2, 14)) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "100"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(0).to(1)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 100,
            events_count: 1,
            amount_cents: 175 # Apply minimum amount
          )
        end

        ### 15 february: Send an event.
        feb15 = DateTime.new(2023, 2, 15)

        # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
        create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 5.days, properties: {amount: "333"})

        travel_to(feb15) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "1000"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(1).to(2)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 1_000,
            events_count: 1,
            amount_cents: 200 # Apply maximum amount
          )
        end

        ### 16 february: Send an event.
        feb16 = DateTime.new(2023, 2, 16)

        travel_to(feb16) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "10000"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(2).to(3)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 10_000,
            events_count: 1,
            amount_cents: 200 # Apply maximum amount
          )

          fetch_current_usage(customer:)

          # NOTE: Notice that our event in the future is taken into account in current usage
          expect(json[:customer_usage][:charges_usage].sole[:units]).to eq("11433.0")
          expect(json[:customer_usage][:charges_usage].sole[:total_aggregated_units]).to eq("11433.0")
          expect(json[:customer_usage][:total_amount_cents]).to eq(775)
        end
      end
    end

    it "creates an pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :percentage_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {
          rate: "5",
          fixed_amount: "1",
          free_units_per_total_aggregation: "3.0"
        }
      )

      subscription = customer.subscriptions.first

      ### 15 february: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "5"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(5)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(100 + 2 * 5) # 2 units not free
      end

      travel_to(DateTime.new(2023, 2, 17)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "1"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(215 - 110)
      end
    end
  end

  describe "with sum_agg / dynamic" do
    let(:aggregation_type) { "sum_agg" }
    let(:field_name) { "amount" }

    it "creates an pay_in_advance fee" do
      ### 26 September: Create subscription.
      sept26 = Time.zone.parse("2024-09-26")

      travel_to(sept26) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :dynamic_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:
      )

      subscription = customer.subscriptions.first

      ### 28th September: Send an event.
      sept28 = Time.zone.parse("2024-09-28")

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: Time.zone.parse("2024-09-30 11:00"), properties: {amount: "9876", precise_total_amount_cents: 9875.6823759})

      travel_to(sept28) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: 5},
              precise_total_amount_cents: "1234.56"
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(5)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(1235)
      end

      travel_to(Time.zone.parse("2024-09-30")) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "1"},
              precise_total_amount_cents: "2.1"
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(1)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(2)
      end
    end
  end

  describe "with count_agg / percentage" do
    let(:aggregation_type) { "count_agg" }
    let(:field_name) { "amount" }

    describe "with free_units_per_events" do
      it "creates an pay_in_advance fee" do
        ### 24 january: Create subscription.
        jan24 = DateTime.new(2023, 1, 24)

        travel_to(jan24) do
          create_subscription(
            {
              external_customer_id: customer.external_id,
              external_id: customer.external_id,
              plan_code: plan.code
            }
          )
        end

        charge = create(
          :percentage_charge,
          :pay_in_advance,
          invoiceable: false,
          plan:,
          billable_metric:,
          properties: {
            rate: "1",
            fixed_amount: "1",
            free_units_per_events: 1
          }
        )

        subscription = customer.subscriptions.first

        ### 15 february: Send an event.
        feb15 = DateTime.new(2023, 2, 15)

        # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
        create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 1.second, properties: {amount: "333"})

        travel_to(feb15) do
          expect do
            create_event(
              {
                code: billable_metric.code,
                transaction_id: SecureRandom.uuid,
                external_subscription_id: subscription.external_id,
                properties: {amount: "5"}
              }
            )
          end.to change { subscription.reload.fees.count }.from(0).to(1)

          fee = subscription.fees.order(created_at: :desc).first
          expect(fee).to have_attributes(
            invoice_id: nil,
            charge_id: charge.id,
            fee_type: "charge",
            pay_in_advance: true,
            units: 1,
            events_count: 1,
            amount_cents: 0
          )
        end
      end
    end
  end

  describe "with sum_agg / graduated_percentage", :premium do
    let(:aggregation_type) { "sum_agg" }
    let(:field_name) { "amount" }

    it "creates an pay_in_advance fee" do
      ### 24 january: Create subscription.
      jan24 = DateTime.new(2023, 1, 24)

      travel_to(jan24) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end

      charge = create(
        :graduated_percentage_charge,
        :pay_in_advance,
        invoiceable: false,
        plan:,
        billable_metric:,
        properties: {
          graduated_percentage_ranges:
           [{"rate" => "20", "to_value" => 100, "from_value" => 0, "flat_amount" => "10"},
             {"rate" => "30", "to_value" => 200, "from_value" => 101, "flat_amount" => "7"},
             {"rate" => "40", "to_value" => nil, "from_value" => 201, "flat_amount" => "5"}]
        }
      )

      subscription = customer.subscriptions.first

      ### 15 february: Send an event.
      feb15 = DateTime.new(2023, 2, 15)

      # Create events with timestamp AFTER the current event to invoice, to ensure `event.timestamp` is used as upper bound.
      create(:event, code: billable_metric.code, organization:, subscription:, timestamp: feb15 + 5.days, properties: {amount: "333"})

      travel_to(feb15) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "50"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(0).to(1)

        fee = subscription.fees.first

        expect(fee.invoice_id).to be_nil
        expect(fee.charge_id).to eq(charge.id)
        expect(fee.pay_in_advance).to eq(true)
        expect(fee.units).to eq(50)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(50 * 20 + 1000) # flat fee = 10, which is 1000 cents
        expect(fee.amount_details).to eq(
          {"graduated_percentage_ranges" => [
            {"rate" => "20.0", "units" => "50.0", "to_value" => 100, "from_value" => 0, "flat_unit_amount" => "10.0",
             "per_unit_total_amount" => "0.4", "total_with_flat_amount" => "20.0"}
          ]}
        )
      end

      travel_to(DateTime.new(2023, 2, 17)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "100"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(1).to(2)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(100)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(50 * 20 + 50 * 30 + 700) # this transactions goes into two tiers and we are including flat fee for the second tier
        expect(fee.amount_details).to eq(
          {"graduated_percentage_ranges" => [
            {"rate" => "20.0", "units" => "50.0", "to_value" => 100, "from_value" => 0, "flat_unit_amount" => "0.0",
             "per_unit_total_amount" => "0.2", "total_with_flat_amount" => "10.0"},
            {"rate" => "30.0", "units" => "50.0", "to_value" => 200, "from_value" => 101, "flat_unit_amount" => "7.0",
             "per_unit_total_amount" => "0.44", "total_with_flat_amount" => "22.0"}
          ]}
        )
      end

      travel_to(DateTime.new(2023, 2, 19)) do
        expect do
          create_event(
            {
              code: billable_metric.code,
              transaction_id: SecureRandom.uuid,
              external_subscription_id: subscription.external_id,
              properties: {amount: "300"}
            }
          )
        end.to change { subscription.reload.fees.count }.from(2).to(3)

        fee = subscription.fees.order(created_at: :desc).first
        expect(fee.units).to eq(300)
        expect(fee.events_count).to eq(1)
        expect(fee.amount_cents).to eq(50 * 30 + 250 * 40 + 500) # this transactions goes into two tiers and we are including flat fee for the second tier
        expect(fee.amount_details).to eq(
          {"graduated_percentage_ranges" => [
            {"rate" => "20.0", "units" => "0.0", "to_value" => 100, "from_value" => 0, "flat_unit_amount" => "0.0",
             "per_unit_total_amount" => "0.0", "total_with_flat_amount" => "0.0"},
            {"rate" => "30.0", "units" => "50.0", "to_value" => 200, "from_value" => 101, "flat_unit_amount" => "0.0",
             "per_unit_total_amount" => "0.3", "total_with_flat_amount" => "15.0"},
            {"rate" => "40.0", "units" => "250.0", "to_value" => nil, "from_value" => 201, "flat_unit_amount" => "5.0",
             "per_unit_total_amount" => "0.42", "total_with_flat_amount" => "105.0"}
          ]}
        )
      end
    end
  end
end
